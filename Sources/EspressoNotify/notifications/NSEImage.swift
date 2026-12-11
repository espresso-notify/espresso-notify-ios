// The image download of the Notification Service Extension.
//
// The extension has about 30 seconds and little memory, so the download is bounded: the body is
// read as a stream and abandoned the moment it passes 4 MB (or when the server announces a larger
// one), the whole download is cut after 10 seconds, and any failure returns nil, so the caller
// delivers the notification without the image.
//
// `package` visibility: the extension target calls it, and the tests reach it through the core
// module, since an extension cannot run in `swift test`.

import Foundation

package enum NSEImage {

    /// The most bytes an image may have.
    package static let maxBytes = 4 * 1024 * 1024
    /// The most time the download may take, in seconds.
    package static let timeout: TimeInterval = 10

    /// Downloads `url` through `session` into a new file of `directory` and returns that file,
    /// or `nil` when the answer is not a 2xx, the image is larger than `maxBytes`, the download
    /// takes longer than `timeout`, or anything else fails. Never throws.
    package static func download(
        from url: URL,
        session: URLSession,
        maxBytes: Int = NSEImage.maxBytes,
        timeout: TimeInterval = NSEImage.timeout,
        directory: URL = FileManager.default.temporaryDirectory
    ) async -> URL? {
        await withTaskGroup(of: URL?.self) { group in
            group.addTask {
                await fetch(url, session: session, maxBytes: maxBytes, timeout: timeout, directory: directory)
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                return nil
            }
            // The first child to finish decides: the file, a failure, or the deadline.
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    private static func fetch(
        _ url: URL, session: URLSession, maxBytes: Int, timeout: TimeInterval, directory: URL
    ) async -> URL? {
        do {
            var request = URLRequest(url: url)
            request.timeoutInterval = timeout
            let (stream, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { return nil }
            if http.expectedContentLength > Int64(maxBytes) { return nil }
            var data = Data()
            for try await byte in stream {
                data.append(byte)
                if data.count > maxBytes { return nil }
            }
            guard !data.isEmpty else { return nil }
            let file = directory
                .appendingPathComponent(UUID().uuidString)
                .appendingPathExtension(fileExtension(contentType: http.value(forHTTPHeaderField: "Content-Type"), url: url))
            try data.write(to: file, options: .atomic)
            return file
        } catch {
            return nil
        }
    }

    /// The system decides the attachment type from the file extension. The content type wins when
    /// it names a type an attachment supports; else the extension of the URL; else `jpg`.
    private static func fileExtension(contentType: String?, url: URL) -> String {
        switch contentType?.split(separator: ";").first?.trimmingCharacters(in: .whitespaces).lowercased() {
        case "image/jpeg", "image/jpg": return "jpg"
        case "image/png": return "png"
        case "image/gif": return "gif"
        default: return url.pathExtension.isEmpty ? "jpg" : url.pathExtension
        }
    }
}
