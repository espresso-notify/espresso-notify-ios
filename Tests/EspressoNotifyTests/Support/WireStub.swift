// A URLProtocol for tests that drive the running SDK (`EspressoNotify.initialize`) end to end:
// it records every request (method, path, body, headers) and answers from a script per path. The
// default answer is 204 with no body. Inject it with
// `EspressoNotify.initialize(_:keychainBackend:sessionConfiguration:)`.

import Foundation

final class WireStub: URLProtocol, @unchecked Sendable {

    struct Hit: Sendable {
        let method: String
        let path: String
        let body: Data?
        let headers: [String: String]

        var json: [String: Any]? { body.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } }
    }

    enum Reply {
        case status(Int, body: Data = Data(), headers: [String: String] = [:])
        case offline
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var hits: [Hit] = []
    nonisolated(unsafe) private static var script: [String: [Reply]] = [:]

    static func reset() { lock.withLock { hits = []; script = [:] } }

    /// The next requests to `path` are answered with these, in order; then 204.
    static func script(_ path: String, _ replies: [Reply]) { lock.withLock { script[path] = replies } }

    static var allHits: [Hit] { lock.withLock { hits } }
    static func hits(to path: String) -> [Hit] { allHits.filter { $0.path == path } }

    /// A session configuration that sends everything to this stub.
    static var sessionConfiguration: URLSessionConfiguration {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [WireStub.self]
        return cfg
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let url = request.url!
        let hit = Hit(method: request.httpMethod ?? "GET", path: url.path, body: request.httpBody ?? Self.readStream(request),
                      headers: request.allHTTPHeaderFields ?? [:])
        let reply: Reply = Self.lock.withLock {
            Self.hits.append(hit)
            guard var queue = Self.script[hit.path], !queue.isEmpty else { return .status(204) }
            let first = queue.removeFirst()
            Self.script[hit.path] = queue
            return first
        }
        switch reply {
        case .offline:
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
        case .status(let code, let body, let headers):
            let response = HTTPURLResponse(url: url, statusCode: code, httpVersion: nil, headerFields: headers)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            if !body.isEmpty { client?.urlProtocol(self, didLoad: body) }
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() {}

    private static func readStream(_ request: URLRequest) -> Data? {
        guard let stream = request.httpBodyStream else { return nil }
        stream.open(); defer { stream.close() }
        var data = Data()
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: 4096)
        defer { buffer.deallocate() }
        while stream.hasBytesAvailable {
            let n = stream.read(buffer, maxLength: 4096)
            if n <= 0 { break }
            data.append(buffer, count: n)
        }
        return data
    }
}
