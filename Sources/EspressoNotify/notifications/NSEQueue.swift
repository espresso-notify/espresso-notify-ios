// The queue file between the Notification Service Extension and the app.
//
// The extension reports `received` for a push the app never saw. It first writes the event here,
// then tries to send it, and removes it from the file when the server answers 2xx. What is left
// is an event the extension could not deliver. The app merges the file into its own queue on
// launch and on every return to the foreground (`EspressoStore.mergeExtensionQueue`) and sends it
// from there, signed like any queued request.
//
//   <App Group container>/espresso_nse_queue.json   [{id, endpoint, body, attempt, createdAt}]
//
// `body` is base64 (JSON `Data`), `createdAt` is ISO 8601. Two processes read and write the file,
// so every access goes through `NSFileCoordinator`. The app removes entries only after it has
// persisted them in its own queue: a crash in between merges an entry twice, and the store
// ignores an id it already holds (and the server counts an event once).
//
// The file format lives in the core module (not in the extension target) because both sides read
// it and only the core module is reachable from the unit tests.

import Foundation

package enum NSEQueue {

    /// File name inside the App Group container.
    package static let fileName = "espresso_nse_queue.json"

    package struct Entry: Codable, Sendable, Equatable {
        package let id: UUID
        package let endpoint: String
        package let body: Data
        package var attempt: Int
        package let createdAt: Date

        package init(id: UUID = UUID(), endpoint: String, body: Data, attempt: Int = 0, createdAt: Date = Date()) {
            self.id = id
            self.endpoint = endpoint
            self.body = body
            self.attempt = attempt
            self.createdAt = createdAt
        }

        private enum CodingKeys: String, CodingKey { case id, endpoint, body, attempt, createdAt }

        /// An entry written before ids existed has none: it gets one when read.
        package init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id        = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
            endpoint  = try c.decode(String.self, forKey: .endpoint)
            body      = try c.decode(Data.self, forKey: .body)
            attempt   = try c.decodeIfPresent(Int.self, forKey: .attempt) ?? 0
            createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
        }
    }

    /// The queue file of an App Group, or `nil` when the group container is not available.
    package static func fileURL(inGroup group: String) -> URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group)?
            .appendingPathComponent(fileName)
    }

    /// Append `entry` to the file (created when absent). With a cipher the file is sealed;
    /// the entry holds a push token. The extension passes the app's key from the shared
    /// Keychain group; without one the file stays plain until the app seals it.
    package static func append(_ entry: Entry, to file: URL, cipher: (any QueueCipher)? = nil) {
        coordinated(file) {
            var entries = read(file, cipher: cipher)
            entries.append(entry)
            write(entries, to: file, cipher: cipher)
        }
    }

    /// Every entry of the file, oldest first; empty when the file is absent or unreadable.
    package static func entries(in file: URL, cipher: (any QueueCipher)? = nil) -> [Entry] {
        var result: [Entry] = []
        coordinated(file) { result = read(file, cipher: cipher) }
        return result
    }

    /// Remove the entries with these ids; the file is deleted when nothing is left. An entry
    /// appended meanwhile by the other process stays.
    package static func remove(ids: Set<UUID>, from file: URL, cipher: (any QueueCipher)? = nil) {
        guard !ids.isEmpty else { return }
        coordinated(file) {
            let kept = read(file, cipher: cipher).filter { !ids.contains($0.id) }
            if kept.isEmpty {
                try? FileManager.default.removeItem(at: file)
            } else {
                write(kept, to: file, cipher: cipher)
            }
        }
    }

    // MARK: - private

    private static func read(_ file: URL, cipher: (any QueueCipher)?) -> [Entry] {
        guard let data = SealedFile.read(file, cipher: cipher) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode([Entry].self, from: data)) ?? []
    }

    private static func write(_ entries: [Entry], to file: URL, cipher: (any QueueCipher)?) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(entries) else { return }
        SealedFile.write(data, to: file, cipher: cipher)
    }

    /// Run `body` while holding the coordinated write lock on `file`; when the coordinator
    /// refuses, run it anyway (the write is still atomic, only the read-modify-write is not).
    private static func coordinated(_ file: URL, _ body: () -> Void) {
        var coordinationError: NSError?
        var ran = false
        NSFileCoordinator(filePresenter: nil).coordinate(
            writingItemAt: file, options: [], error: &coordinationError
        ) { _ in
            ran = true
            body()
        }
        if !ran { body() }
    }
}
