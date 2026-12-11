// The allow-list decides which notification links open.
//
// The rules are those of the React Native `_deepLinkVerdict` and the Android `DeepLinkPolicy`.
// The link in the fixture apns_category_thread.json is `myapp://offers/spring`.

import XCTest
@testable import EspressoNotify

final class DeepLinkPolicyTests: XCTestCase {

    private func verdict(_ url: String, _ allow: [String]) -> DeepLinkVerdict {
        DeepLinkPolicy(allowList: allow).verdict(for: url)
    }

    func testTheFixtureLinkOpensWhenItsSchemeIsListed() throws {
        let url = try XCTUnwrap(try ContractFixtures.object("apns_category_thread.json")["url"] as? String)
        XCTAssertEqual(url, "myapp://offers/spring")
        XCTAssertEqual(verdict(url, ["myapp://"]), .ok)
        XCTAssertEqual(verdict(url, ["myapp:"]), .ok)
        XCTAssertEqual(verdict(url, ["MyApp://"]), .ok, "schemes compare case-insensitively")
        XCTAssertEqual(verdict("MYAPP://offers/spring", ["myapp://"]), .ok)
    }

    func testAnEmptyListOrAnotherSchemeOpensNothing() {
        XCTAssertEqual(verdict("myapp://offers/spring", []), .notAllowed)
        XCTAssertEqual(verdict("myapp://offers/spring", ["otherapp://"]), .notAllowed)
        XCTAssertEqual(verdict("https://shop.example.com/a", ["myapp://"]), .notAllowed)
    }

    func testAHostEntryAllowsThatHostOnly() {
        let allow = ["https://shop.example.com"]
        XCTAssertEqual(verdict("https://shop.example.com/offers?x=1#top", allow), .ok)
        XCTAssertEqual(verdict("https://SHOP.example.com/offers", allow), .ok)
        XCTAssertEqual(verdict("https://evil.example.com/offers", allow), .notAllowed)
        XCTAssertEqual(verdict("https://shop.example.com.evil.test/offers", allow), .notAllowed)
        XCTAssertEqual(verdict("http://shop.example.com/offers", allow), .notAllowed, "another scheme is not the listed origin")
        XCTAssertEqual(verdict("https://shop.example.com:8443/offers", allow), .notAllowed, "the port is part of the host")
        XCTAssertEqual(verdict("https://shop.example.com:8443/offers", ["https://shop.example.com:8443"]), .ok)
    }

    func testACustomSchemeHostEntryAllowsThatHostOnly() {
        XCTAssertEqual(verdict("myapp://offers/spring", ["myapp://offers"]), .ok)
        XCTAssertEqual(verdict("myapp://orders/1", ["myapp://offers"]), .notAllowed)
    }

    func testHttpsAloneAllowsEveryHttpsLink() {
        XCTAssertEqual(verdict("https://anything.example.com/a", ["https://"]), .ok)
        XCTAssertEqual(verdict("http://anything.example.com/a", ["https://"]), .notAllowed)
    }

    func testSchemesThatAreNeverOpenedStayRefusedWhateverTheListSays() {
        for scheme in ["javascript", "data", "file", "vbscript", "blob", "about", "intent", "content"] {
            XCTAssertEqual(verdict("\(scheme):alert(1)", ["\(scheme):", "\(scheme)://"]), .refused, scheme)
            XCTAssertEqual(verdict("\(scheme.uppercased()):alert(1)", ["\(scheme):"]), .refused, scheme)
        }
        XCTAssertEqual(verdict("file:///private/var/a", ["file://"]), .refused)
    }

    func testMalformedLinksAreRefused() {
        let allow = ["myapp://", "https://"]
        XCTAssertEqual(verdict(String(repeating: "a", count: 2049), allow), .refused, "no scheme and too long")
        XCTAssertEqual(verdict("myapp://" + String(repeating: "a", count: 2041), allow), .refused, "2049 characters")
        XCTAssertEqual(verdict("myapp://" + String(repeating: "a", count: 2040), allow), .ok, "2048 characters")
        XCTAssertEqual(verdict("myapp://offers/spring now", allow), .refused, "a space")
        XCTAssertEqual(verdict("myapp://offers/\u{0007}", allow), .refused, "a control character")
        XCTAssertEqual(verdict("myapp://offers/\u{00A0}x", allow), .refused, "a no-break space")
        XCTAssertEqual(verdict("offers/spring", allow), .refused, "no scheme")
        XCTAssertEqual(verdict("", allow), .refused)
        XCTAssertEqual(verdict("https://user:pw@shop.example.com/a", allow), .refused, "credentials")
        XCTAssertEqual(verdict("https:///path", allow), .refused, "no host")
        XCTAssertEqual(verdict("https://", allow), .refused)
    }

    func testEntriesOfAnotherShapeAreIgnored() {
        let allow = ["shop.example.com", "https://shop.example.com/path", "*", "", "://", "myapp", "http s://x"]
        XCTAssertEqual(verdict("https://shop.example.com/a", allow), .notAllowed)
        XCTAssertEqual(verdict("myapp://offers", allow), .notAllowed)
    }
}

// feature: tracking.deep-links
