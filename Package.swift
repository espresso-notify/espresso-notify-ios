// swift-tools-version:6.0
// EspressoNotify iOS SDK — Swift Package Manager manifest.
// Current version: determined by git tag (e.g. 0.1.0).
// Consumers add via Xcode: File > Add Package Dependency
//   URL: https://github.com/espresso-notify/espresso-notify-ios
//   Version rule: .upToNextMajor(from: "0.1.0")
// See sdk-ios/RELEASE.md for the full release process.
//
// This package has no Firebase dependency. Firebase support is the
// separate package in sdk-ios-fcm/ (EspressoNotifyFCM), which depends on this one.
// baseURL is an init param — NOT string-replaced (no obfuscate.mjs pattern).
import PackageDescription

let package = Package(
    name: "EspressoNotify",
    // iOS 15+ is the production target. macOS 12+ is listed only because the unit tests
    // run on the macOS host with `swift test`; the SDK is not offered on macOS.
    //
    // UIKit is NOT available on macOS: any source file that uses UIKit/UIDevice APIs
    // MUST guard them with `#if canImport(UIKit)`, or `swift build` on macOS breaks.
    platforms: [.iOS(.v15), .macOS(.v12)],
    products: [
        .library(name: "EspressoNotify",                 targets: ["EspressoNotify"]),
        .library(name: "EspressoNotifyServiceExtension", targets: ["EspressoNotifyServiceExtension"]),
    ],
    targets: [
        // ── Core ─────────────────────────────────────────────────────────────
        .target(
            name: "EspressoNotify",
            dependencies: [],
            // PrivacyInfo must be bundled in the core target
            resources: [.copy("resources/PrivacyInfo.xcprivacy")],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),

        // ── Service Extension helper ──────────────────────────────────────────
        .target(
            name: "EspressoNotifyServiceExtension",
            dependencies: ["EspressoNotify"],
            // NSE also ships a PrivacyInfo so the extension target's bundle is complete
            resources: [.copy("PrivacyInfo.xcprivacy")],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),

        // ── Sample App ──────────────────────────────────────────
        // Minimal SwiftUI sample demonstrating initialize/consent/permission/track.
        // Compiled with `swift build` for API-surface verification; run via Xcode
        // on device/simulator for the actual push flow (iOS requires APNs entitlement).
        .executableTarget(
            name: "EspressoNotifySampleApp",
            dependencies: ["EspressoNotify"],
            path: "Sources/EspressoNotifySampleApp",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),

        // ── Tests ─────────────────────────────────────────────────────────────
        // Fixtures/contract holds the wire shapes generated from the backend; tests
        // that touch the wire read these files and no hand-written stub of the backend.
        .testTarget(
            name: "EspressoNotifyTests",
            // The sample app is a dependency of the tests only to test its push forwarding.
            dependencies: ["EspressoNotify", "EspressoNotifySampleApp"],
            resources: [.copy("Fixtures")]
        ),
    ]
)
