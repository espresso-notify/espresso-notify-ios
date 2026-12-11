// DeviceModel — the brand and the model of the device.
//
// The system reports the hardware identifier of an iPhone ("iPhone15,3"). The name the person knows
// ("iPhone 14 Pro Max") is in the small table below, so the dashboard shows a name and not a code.
// An identifier the table does not know travels as it is: the column is never silently empty when the
// platform knows the model, and a device newer than the table keeps its raw identifier.
//
// The personal name the person gave the device (`UIDevice.current.name`) is NEVER read here:
// it is personal data, and reading it needs an entitlement on iOS 16 and later.

import Foundation

#if canImport(Darwin)
import Darwin
#endif

/// The brand and the model of the device.
enum DeviceModel {

    /// The brand of every device this SDK runs on.
    static let brand = "Apple"

    /// The marketing name of each hardware identifier the table knows.
    ///
    /// A device newer than this table travels with its raw identifier (see `marketingName(for:)`).
    static let marketingNames: [String: String] = [
        // iPhone
        "iPhone8,1": "iPhone 6s",
        "iPhone8,2": "iPhone 6s Plus",
        "iPhone8,4": "iPhone SE (1st generation)",
        "iPhone9,1": "iPhone 7",
        "iPhone9,2": "iPhone 7",
        "iPhone9,3": "iPhone 7 Plus",
        "iPhone9,4": "iPhone 7 Plus",
        "iPhone10,1": "iPhone 8",
        "iPhone10,4": "iPhone 8",
        "iPhone10,2": "iPhone 8 Plus",
        "iPhone10,5": "iPhone 8 Plus",
        "iPhone10,3": "iPhone X",
        "iPhone10,6": "iPhone X",
        "iPhone11,2": "iPhone XS",
        "iPhone11,4": "iPhone XS Max",
        "iPhone11,6": "iPhone XS Max",
        "iPhone11,8": "iPhone XR",
        "iPhone12,1": "iPhone 11",
        "iPhone12,3": "iPhone 11 Pro",
        "iPhone12,5": "iPhone 11 Pro Max",
        "iPhone12,8": "iPhone SE (2nd generation)",
        "iPhone13,1": "iPhone 12 mini",
        "iPhone13,2": "iPhone 12",
        "iPhone13,3": "iPhone 12 Pro",
        "iPhone13,4": "iPhone 12 Pro Max",
        "iPhone14,2": "iPhone 13 Pro",
        "iPhone14,3": "iPhone 13 Pro Max",
        "iPhone14,4": "iPhone 13 mini",
        "iPhone14,5": "iPhone 13",
        "iPhone14,6": "iPhone SE (3rd generation)",
        "iPhone14,7": "iPhone 14",
        "iPhone14,8": "iPhone 14 Plus",
        "iPhone15,2": "iPhone 14 Pro",
        "iPhone15,3": "iPhone 14 Pro Max",
        "iPhone15,4": "iPhone 15",
        "iPhone15,5": "iPhone 15 Plus",
        "iPhone16,1": "iPhone 15 Pro",
        "iPhone16,2": "iPhone 15 Pro Max",
        "iPhone17,1": "iPhone 16 Pro",
        "iPhone17,2": "iPhone 16 Pro Max",
        "iPhone17,3": "iPhone 16",
        "iPhone17,4": "iPhone 16 Plus",
        "iPhone17,5": "iPhone 16e",
        // iPad
        "iPad8,9": "iPad Pro 11-inch (2nd generation)",
        "iPad8,10": "iPad Pro 11-inch (2nd generation)",
        "iPad8,11": "iPad Pro 12.9-inch (2nd generation)",
        "iPad8,12": "iPad Pro 12.9-inch (2nd generation)",
        "iPad11,1": "iPad mini (5th generation)",
        "iPad11,3": "iPad mini (5th generation)",
        "iPad11,6": "iPad (8th generation)",
        "iPad11,7": "iPad (8th generation)",
        "iPad12,1": "iPad (9th generation)",
        "iPad12,2": "iPad (9th generation)",
        "iPad13,1": "iPad Air (4th generation)",
        "iPad13,2": "iPad Air (4th generation)",
        "iPad13,4": "iPad Pro 11-inch (4th generation)",
        "iPad13,5": "iPad Pro 11-inch (4th generation)",
        "iPad13,6": "iPad Pro 11-inch (4th generation)",
        "iPad13,7": "iPad Pro 11-inch (4th generation)",
        "iPad13,8": "iPad Pro 12.9-inch (4th generation)",
        "iPad13,9": "iPad Pro 12.9-inch (4th generation)",
        "iPad13,10": "iPad Pro 12.9-inch (4th generation)",
        "iPad13,11": "iPad Pro 12.9-inch (4th generation)",
        // iPod
        "iPod9,1": "iPod touch (7th generation)",
    ]

    /// The marketing name of a hardware identifier, or the identifier itself when the table does not know it.
    ///
    /// An empty identifier gives an empty text: nothing is invented.
    static func marketingName(for identifier: String) -> String {
        let key = identifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return "" }
        return marketingNames[key] ?? key
    }

    /// The hardware identifier of the device ("iPhone15,3"), or an empty text when the system does not say it.
    ///
    /// It is the machine name of the system, which names the model and not the device of the person.
    static func hardwareIdentifier() -> String {
        var info = utsname()
        guard uname(&info) == 0 else { return "" }
        var identifier = ""
        for element in Mirror(reflecting: info.machine).children {
            guard let byte = element.value as? Int8, byte != 0 else { break }
            identifier.append(Character(UnicodeScalar(UInt8(bitPattern: byte))))
        }
        return identifier.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The marketing name of the device this SDK runs on, or its raw identifier when the table does not know it.
    static func modelName() -> String {
        marketingName(for: hardwareIdentifier())
    }
}
