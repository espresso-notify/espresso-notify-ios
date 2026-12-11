// What the SDK refuses before a request leaves the device.
//
//   plain http   `baseURL` must be `https`. `http` is for a debug build only (a local server, a
//                test double); a release build refuses it, so a misconfigured app cannot send the
//                project key and the device data in clear text. `isDebugBuild` is the compile-time
//                `DEBUG` flag of the build that includes the SDK (SwiftPM passes `-DDEBUG` to a
//                package built in the Debug configuration).
//   pinning      with `EspressoConfig.requirePinning` on, a request is refused, and nothing reaches
//                the network, while no pin is configured: an app that asked for pinning must never
//                run without it by mistake (React Native: `PINNING_NOT_ACTIVE`).

import Foundation

enum TransportPolicy {

    /// Whether the SDK was compiled into a debug build.
    static let isDebugBuild: Bool = {
        #if DEBUG
        return true
        #else
        return false
        #endif
    }()

    /// Refuse a `baseURL` that is not `https`, except `http` in a debug build.
    static func validate(baseURL: URL, isDebugBuild: Bool = TransportPolicy.isDebugBuild) throws {
        switch baseURL.scheme?.lowercased() {
        case "https":
            return
        case "http" where isDebugBuild:
            EspressoLog.warn("baseURL uses plain http: allowed in a debug build only")
        case "http":
            throw EspressoNotifyError.invalidArgument(
                "baseURL must use https; plain http is allowed in debug builds only")
        default:
            throw EspressoNotifyError.invalidArgument("baseURL must be an https URL")
        }
    }

    /// Whether a request may go out: with `requirePinning` on, only when a pin is configured.
    static func pinningAllowsRequest(requirePinning: Bool, pins: [String]) -> Bool {
        !requirePinning || !pins.isEmpty
    }
}
