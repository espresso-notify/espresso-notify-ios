// The queue files are encrypted at rest and written atomically.
//
//   - the queue file is not plain JSON and holds no token, user id or event name
//   - a relaunch with the same key reads it; another key, damage or a changed byte empties it
//   - a plain file of an earlier build is read and sealed on the next write
//   - a write that cannot seal keeps the old queue as it was; no temporary file is left
//   - the key is made once, kept in the Keychain, and not at start (nothing is stored before the queue is written)
//   - the running SDK seals; the extension's queue file is sealed with the shared key
//   - an erase leaves no key and no file
//
// A real AES-GCM cipher is used throughout; the key sits in the in-memory keychain.

import XCTest
import CryptoKit
@testable import EspressoNotify

private struct FailingCipher: QueueCipher {
    func seal(_ plaintext: Data) throws -> Data { throw QueueCipherError.notSealed }
    func open(_ sealed: Data) throws -> Data { throw QueueCipherError.notSealed }
}

final class EncryptedQueueTests: XCTestCase {

    private let token = "a1b2c3d4e5f60718293a4b5c6d7e8f90a1b2c3d4e5f60718293a4b5c6d7e8f90"
    private let track = "/v1/notifications/track"

    private func dir() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("espresso_sealed_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func keychain(_ backend: InMemoryKeychainBackend = InMemoryKeychainBackend()) -> KeychainStore {
        KeychainStore(service: "com.espressonotify.sdk", accessGroup: nil, backend: backend)
    }

    private func body(_ event: String = "opened", id: Int = 8123) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["event": event, "notification_id": id, "push_token": token], options: .sortedKeys)
    }

    /// A store that cannot send (the network is down), so the events stay queued on disk.
    private func offlineStore(_ dir: URL, cipher: (any QueueCipher)?) -> EspressoStore {
        let transport = StubTransport()
        transport.setResponses([.failure(URLError(.notConnectedToInternet))])
        return EspressoStore(transport: transport, container: dir, queueCipher: cipher)
    }

    private func queueFile(_ dir: URL) -> URL { dir.appendingPathComponent("espresso_queue.json") }


    func testEQ1_theQueueFileIsNotPlainJsonAndHoldsNothingReadable() async throws {
        let dir = try dir()
        let cipher = KeychainQueueCipher(keychain: keychain())
        let store = offlineStore(dir, cipher: cipher)
        await store.setLastToken(token)
        await store.enqueue(endpoint: track, body: try body("clicked", id: 7771), triggerFlush: false)

        let bytes = try Data(contentsOf: queueFile(dir))
        XCTAssertTrue(bytes.starts(with: Data("ESQ1".utf8)), "a sealed file")
        XCTAssertThrowsError(try JSONSerialization.jsonObject(with: bytes), "not JSON")
        for secret in [token, "clicked", "7771", "push_token", "opened", "/v1/notifications/track"] {
            XCTAssertNil(bytes.range(of: Data(secret.utf8)), "\(secret) must not be readable in the file")
        }
        // Authenticated encryption: the same plaintext seals to different bytes each time.
        let again = try AESGCMQueueCipher(key: SymmetricKey(size: .bits256)).seal(Data("same".utf8))
        let twice = try AESGCMQueueCipher(key: SymmetricKey(size: .bits256)).seal(Data("same".utf8))
        XCTAssertNotEqual(again, twice)
    }


    func testEQ2_aRelaunchWithTheSameKeyReadsTheQueue() async throws {
        let dir = try dir()
        let backend = InMemoryKeychainBackend()
        let first = offlineStore(dir, cipher: KeychainQueueCipher(keychain: keychain(backend)))
        await first.enqueue(endpoint: track, body: try body("opened", id: 1), triggerFlush: false)
        await first.enqueue(endpoint: track, body: try body("clicked", id: 2), triggerFlush: false)

        let relaunched = offlineStore(dir, cipher: KeychainQueueCipher(keychain: keychain(backend)))
        let events = await relaunched.queue
        XCTAssertEqual(events.count, 2)
        XCTAssertEqual(events.map(\.body), [try body("opened", id: 1), try body("clicked", id: 2)])
    }

    func testEQ2b_anotherKeyDamageOrAChangedByteEmptiesTheQueueWithoutBlockingIt() async throws {
        let dir = try dir()
        let first = offlineStore(dir, cipher: KeychainQueueCipher(keychain: keychain()))
        await first.enqueue(endpoint: track, body: try body(), triggerFlush: false)
        let good = try Data(contentsOf: queueFile(dir))

        // Another device's key.
        let foreign = offlineStore(dir, cipher: KeychainQueueCipher(keychain: keychain()))
        let foreignCount = await foreign.queueCount
        XCTAssertEqual(foreignCount, 0)

        // A changed byte in the ciphertext (the tag no longer matches).
        var tampered = good
        tampered[tampered.count - 20] ^= 0xFF
        try tampered.write(to: queueFile(dir))
        let backend = InMemoryKeychainBackend()
        let sameKey = KeychainQueueCipher(keychain: keychain(backend))
        _ = try sameKey.seal(Data("seed".utf8))                       // creates the key of this keychain
        let damaged = offlineStore(dir, cipher: sameKey)
        let damagedCount = await damaged.queueCount
        XCTAssertEqual(damagedCount, 0)

        // The queue keeps working: a new event is queued and sealed over the discarded file.
        await damaged.enqueue(endpoint: track, body: try body("received", id: 5), triggerFlush: false)
        let after = await damaged.queueCount
        XCTAssertEqual(after, 1)
        let reopened = offlineStore(dir, cipher: sameKey)
        let reopenedCount = await reopened.queueCount
        XCTAssertEqual(reopenedCount, 1)

        // Truncated and empty files.
        try Data(good.prefix(6)).write(to: queueFile(dir))
        let truncated = offlineStore(dir, cipher: sameKey)
        let truncatedCount = await truncated.queueCount
        XCTAssertEqual(truncatedCount, 0)
    }


    func testEQ3_aPlainFileOfAnEarlierBuildIsReadAndSealedOnTheNextWrite() async throws {
        let dir = try dir()
        let plainStore = offlineStore(dir, cipher: nil)                // an earlier build, or a unit test
        await plainStore.enqueue(endpoint: track, body: try body("opened", id: 1), triggerFlush: false)
        XCTAssertNotNil(try? JSONSerialization.jsonObject(with: Data(contentsOf: queueFile(dir))), "plain JSON")

        let sealing = offlineStore(dir, cipher: KeychainQueueCipher(keychain: keychain()))
        let read = await sealing.queueCount
        XCTAssertEqual(read, 1, "the earlier queue is not lost")

        await sealing.enqueue(endpoint: track, body: try body("clicked", id: 2), triggerFlush: false)
        let bytes = try Data(contentsOf: queueFile(dir))
        XCTAssertTrue(bytes.starts(with: Data("ESQ1".utf8)), "sealed from the first write")
        XCTAssertNil(bytes.range(of: Data(token.utf8)))
    }


    func testEQ4_aWriteThatCannotSealKeepsTheOldQueueAndLeavesNoTemporaryFile() async throws {
        let dir = try dir()
        let cipher = KeychainQueueCipher(keychain: keychain())
        let store = offlineStore(dir, cipher: cipher)
        await store.enqueue(endpoint: track, body: try body("opened", id: 1), triggerFlush: false)
        let before = try Data(contentsOf: queueFile(dir))

        // The same file written by a store whose cipher fails: nothing changes on disk.
        let ok = SealedFile.write(Data("[]".utf8), to: queueFile(dir), cipher: FailingCipher())
        XCTAssertFalse(ok)
        XCTAssertEqual(try Data(contentsOf: queueFile(dir)), before, "byte for byte the old queue")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path), ["espresso_queue.json"], "no temporary file")

        // And through the store: a failing cipher never overwrites the file.
        let failing = offlineStore(dir, cipher: FailingCipher())
        await failing.enqueue(endpoint: track, body: try body("clicked", id: 2), triggerFlush: false)
        XCTAssertEqual(try Data(contentsOf: queueFile(dir)), before)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path), ["espresso_queue.json"])
    }

    func testEQ4b_aSuccessfulWriteReplacesTheFileInOneStep() async throws {
        let dir = try dir()
        let cipher = KeychainQueueCipher(keychain: keychain())
        let store = offlineStore(dir, cipher: cipher)
        for i in 1...5 { await store.enqueue(endpoint: track, body: try body("opened", id: i), triggerFlush: false) }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path), ["espresso_queue.json"])
        let reread = offlineStore(dir, cipher: cipher)
        let count = await reread.queueCount
        XCTAssertEqual(count, 5)
    }


    func testEQ5_theKeyIsMadeOnceKeptInTheKeychainAndNotAtStart() async throws {
        let backend = InMemoryKeychainBackend()
        let kc = keychain(backend)
        let cipher = KeychainQueueCipher(keychain: kc)
        XCTAssertEqual(backend.count, 0, "no key until the queue is written")
        XCTAssertThrowsError(try cipher.open(Data("ESQ1....".utf8)), "opening never creates a key")
        XCTAssertEqual(backend.count, 0)

        let sealed = try cipher.seal(Data("hello".utf8))
        let stored = try XCTUnwrap(kc.string(forKey: KeychainStore.Keys.queueKey))
        XCTAssertEqual(Data(base64Encoded: stored)?.count, 32, "an AES-256 key")

        // Another cipher over the same keychain uses the same key; the key is not made again.
        let second = KeychainQueueCipher(keychain: kc)
        XCTAssertEqual(try second.open(sealed), Data("hello".utf8))
        XCTAssertEqual(kc.string(forKey: KeychainStore.Keys.queueKey), stored)
    }


    func testEQ6_theRunningSdkSealsItsQueue() async throws {
        WireStub.reset()
        EspressoNotify.runtime = nil
        defer { EspressoNotify.runtime = nil; WireStub.reset() }
        try EspressoNotify.initialize(EspressoConfig(projectId: "pk_test_abc123"), keychainBackend: InMemoryKeychainBackend(),
                                      sessionConfiguration: WireStub.sessionConfiguration)
        let store = try XCTUnwrap(EspressoNotify.runtime?.store)
        let cipher = await store.queueCipher
        XCTAssertTrue(cipher is KeychainQueueCipher)
        let file = await store.fileURL

        WireStub.script(track, [.offline, .offline, .offline])
        await store.setLastToken(token)
        EspressoNotify.trackEvent("signed_up")
        for _ in 0..<300 {
            if await store.queueCount == 1, FileManager.default.fileExists(atPath: file.path) { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let bytes = try Data(contentsOf: file)
        XCTAssertTrue(bytes.starts(with: Data("ESQ1".utf8)))
        XCTAssertNil(bytes.range(of: Data("signed_up".utf8)))
        XCTAssertNil(bytes.range(of: Data(token.utf8)))
    }

    func testEQ6b_theExtensionQueueFileIsSealedWithTheSharedKey() throws {
        let file = try dir().appendingPathComponent(NSEQueue.fileName)
        let cipher = try XCTUnwrap(AESGCMQueueCipher(storedKeyBase64: SymmetricKey(size: .bits256).withUnsafeBytes { Data($0).base64EncodedString() }))
        let entry = NSEQueue.Entry(endpoint: track, body: try body("received", id: 4242))

        NSEQueue.append(entry, to: file, cipher: cipher)

        let bytes = try Data(contentsOf: file)
        XCTAssertTrue(bytes.starts(with: Data("ESQ1".utf8)))
        XCTAssertNil(bytes.range(of: Data(token.utf8)), "the push token is not readable")
        XCTAssertEqual(NSEQueue.entries(in: file, cipher: cipher).map(\.id), [entry.id])
        XCTAssertEqual(NSEQueue.entries(in: file, cipher: nil).count, 0, "without the key the file is unreadable, not misread")

        NSEQueue.remove(ids: [entry.id], from: file, cipher: cipher)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testEQ6c_theAppMergesASealedExtensionFileAndAPlainOne() async throws {
        let dir = try dir()
        let backend = InMemoryKeychainBackend()
        let cipher = KeychainQueueCipher(keychain: keychain(backend))
        _ = try cipher.seal(Data("seed".utf8))
        let stored = try XCTUnwrap(keychain(backend).string(forKey: KeychainStore.Keys.queueKey))
        let extensionCipher = try XCTUnwrap(AESGCMQueueCipher(storedKeyBase64: stored))
        let file = dir.appendingPathComponent(NSEQueue.fileName)
        NSEQueue.append(NSEQueue.Entry(endpoint: track, body: try body("received", id: 1)), to: file, cipher: extensionCipher)

        let store = offlineStore(dir, cipher: cipher)
        await store.mergeExtensionQueue()
        var count = await store.queueCount
        XCTAssertEqual(count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))

        // The extension had no key yet and wrote plain: the app still merges it.
        NSEQueue.append(NSEQueue.Entry(endpoint: track, body: try body("received", id: 2)), to: file, cipher: nil)
        await store.mergeExtensionQueue()
        count = await store.queueCount
        XCTAssertEqual(count, 2)
    }


    func testEQ7_anEraseLeavesNoKeyAndNoFile() async throws {
        let dir = try dir()
        let backend = InMemoryKeychainBackend()
        let kc = keychain(backend)
        let store = offlineStore(dir, cipher: KeychainQueueCipher(keychain: kc))
        await store.enqueue(endpoint: track, body: try body(), triggerFlush: false)
        XCTAssertNotNil(kc.string(forKey: KeychainStore.Keys.queueKey))

        WipeHelper.wipeAll(keychainStore: kc, container: dir, appGroupId: nil)
        await store.eraseAll()

        XCTAssertNil(kc.string(forKey: KeychainStore.Keys.queueKey))
        XCTAssertEqual(backend.count, 0)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path), [])
    }
}

// feature: queue.offline
