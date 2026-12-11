// The badge count the SDK keeps in the App Group: the Notification Service Extension adds the
// `espresso_badge_increment` of a push to it, and everything that sets the badge writes the same number
// (an `aps.badge` in a push, `setBadgeCount`, the clear on open), so the next increment starts from what
// the user sees. Best effort: two pushes handled at the same instant can read the same count.
//
// Without an App Group the extension cannot read the count: an increment counts over 0.
//
// feature: delivery.badge-on-send

import Foundation

package enum BadgeCount {

    /// The key in the App Group defaults.
    package static let key = "badge.count"

    /// Upper bound of a stored count, so a corrupt value cannot overflow the increment.
    private static let ceiling = 1_000_000

    /// The stored count; 0 when nothing is stored or there is no App Group.
    package static func read(appGroupId: String?) -> Int {
        guard let appGroupId, !appGroupId.isEmpty, let defaults = UserDefaults(suiteName: appGroupId) else { return 0 }
        return max(0, min(defaults.integer(forKey: key), ceiling))
    }

    /// Store `count` (a negative one is not a badge and is ignored); a no-op without an App Group.
    package static func write(_ count: Int, appGroupId: String?) {
        guard count >= 0, let appGroupId, !appGroupId.isEmpty,
              let defaults = UserDefaults(suiteName: appGroupId) else { return }
        defaults.set(min(count, ceiling), forKey: key)
    }

    /// The increment a push carries (`espresso_badge_increment`, a number or a numeric string), or `nil`
    /// when it carries none or an invalid one (the server accepts 1 to 99).
    package static func increment(in userInfo: [AnyHashable: Any]) -> Int? {
        let raw = userInfo["espresso_badge_increment"]
        let value: Int?
        if let number = raw as? NSNumber { value = number.intValue }
        else if let text = raw as? String { value = Int(text.trimmingCharacters(in: .whitespaces)) }
        else { value = nil }
        guard let value, (1...99).contains(value) else { return nil }
        return value
    }

    /// The `aps.badge` a push carries, or `nil`.
    package static func set(in userInfo: [AnyHashable: Any]) -> Int? {
        guard let aps = userInfo["aps"] as? [AnyHashable: Any], let badge = aps["badge"] as? NSNumber else { return nil }
        let value = badge.intValue
        return value >= 0 ? value : nil
    }

    /// What the extension does to the count of a push: an `aps.badge` overwrites it (the system shows that
    /// value itself), an increment adds to it. Returns the badge the content must carry (only for an
    /// increment), or `nil` when the badge is not the extension's to set.
    package static func apply(userInfo: [AnyHashable: Any], appGroupId: String?) -> Int? {
        if let set = set(in: userInfo) {
            write(set, appGroupId: appGroupId)
            return nil
        }
        guard let step = increment(in: userInfo) else { return nil }
        let hasGroup = !(appGroupId ?? "").isEmpty
        if !hasGroup { NSEProcessor.warnOnce() }
        let next = min(read(appGroupId: appGroupId) + step, ceiling)
        write(next, appGroupId: appGroupId)
        return next
    }
}
