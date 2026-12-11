// A transport for tests that need a different answer per path and per call: each path has a queue
// of results (a status or an error); when the queue is empty the call succeeds. Every call is
// recorded in order. `sendDecodable` answers with the generated fixture register_response.json.

import Foundation
@testable import EspressoNotify

final class ScriptedTransport: EspressoTransportingWithBody, @unchecked Sendable {
    struct Call: Sendable {
        let request: EspressoRequest
        let op: String
    }

    private let lock = NSLock()
    private var script: [String: [Result<Int, Error>]] = [:]
    private var recorded: [Call] = []
    private var answers: [String: Data] = [:]
    private let registerBody: Data
    private var beforeAnswer: [String: @Sendable () async -> Void] = [:]

    init() {
        registerBody = (try? ContractFixtures.body("register_response.json")) ?? Data()
    }

    /// What `sendDecodable` decodes for `path` (default: the generated register_response fixture).
    func answer(_ path: String, with body: Data) {
        lock.withLock { answers[path] = body }
    }

    /// The next calls to `path` get these results, in order.
    func script(_ path: String, _ results: [Result<Int, Error>]) {
        lock.withLock { script[path] = results }
    }

    /// Runs `action` once, while the next call to `path` is on its way (before it is answered): what the app does
    /// meanwhile, such as a logout during a token rotation.
    func whileAnswering(_ path: String, _ action: @escaping @Sendable () async -> Void) {
        lock.withLock { beforeAnswer[path] = action }
    }

    private func runPending(for request: EspressoRequest) async {
        let action = lock.withLock { beforeAnswer.removeValue(forKey: request.path) }
        await action?()
    }

    var calls: [Call] { lock.withLock { recorded } }
    var paths: [String] { calls.map(\.request.path) }
    func calls(to path: String) -> [Call] { calls.filter { $0.request.path == path } }

    /// The `index`-th call to `path` (a negative index counts from the end); throws when absent.
    func call(_ path: String, _ index: Int = 0) throws -> Call {
        let matching = calls(to: path)
        let position = index < 0 ? matching.count + index : index
        guard matching.indices.contains(position) else {
            throw URLError(.resourceUnavailable, userInfo: [NSLocalizedDescriptionKey: "no call #\(index) to \(path)"])
        }
        return matching[position]
    }

    func body(of call: Call) throws -> [String: Any] {
        let data = try XCTUnwrapData(call.request.body)
        return (try JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }

    private func next(for request: EspressoRequest, op: String) -> Result<Int, Error> {
        lock.withLock {
            recorded.append(Call(request: request, op: op))
            guard var queue = script[request.path], !queue.isEmpty else { return .success(200) }
            let first = queue.removeFirst()
            script[request.path] = queue
            return first
        }
    }

    @discardableResult
    func send(_ request: EspressoRequest, op: String) async throws -> Int {
        let result = next(for: request, op: op)
        await runPending(for: request)
        return try result.get()
    }

    func sendDecodable<T: Decodable>(_ request: EspressoRequest, op: String) async throws -> T {
        let result = next(for: request, op: op)
        await runPending(for: request)
        _ = try result.get()
        let body = lock.withLock { answers[request.path] } ?? registerBody
        return try JSONDecoder().decode(T.self, from: body)
    }

    func makeURLRequest(_ request: EspressoRequest) -> URLRequest {
        URLRequest(url: URL(string: "https://api.espressonotify.com" + request.path)!)
    }
}

private func XCTUnwrapData(_ data: Data?) throws -> Data {
    guard let data else { throw URLError(.zeroByteResource) }
    return data
}

/// An `EspressoNotifyError.http` the way the transport raises it.
func httpFailure(_ status: Int, code: String? = nil, retryAfter: Int? = nil, path: String = "/v1/devices/register")
    -> Result<Int, Error> {
    .failure(EspressoNotifyError.http(status: status, code: code, retryAfter: retryAfter, path: path))
}
