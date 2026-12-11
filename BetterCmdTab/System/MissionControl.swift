import CoreGraphics
import Foundation

enum MissionControl {
    /// Read window metadata off the main thread. The overlay's title can be
    /// redacted without Screen Recording access, so use its owner and geometry.
    static func isOpen() -> Bool {
        guard let windows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [NSDictionary]
        else { return false }

        var displayCount: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &displayCount) == .success, displayCount > 0 else { return false }
        var displays = [CGDirectDisplayID](repeating: 0, count: Int(displayCount))
        guard CGGetActiveDisplayList(displayCount, &displays, &displayCount) == .success else { return false }
        let displayBounds = displays.prefix(Int(displayCount)).map(CGDisplayBounds)
        let acceptsDockShield: Bool
        if #available(macOS 27, *) {
            acceptsDockShield = false
        } else {
            acceptsDockShield = true
        }

        return windows.contains { window in
            guard let owner = window[kCGWindowOwnerName] as? String,
                  let layer = window[kCGWindowLayer] as? Int,
                  let info = window[kCGWindowBounds] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: info as CFDictionary) else { return false }
            return isOverlay(owner: owner, layer: layer, bounds: bounds, displays: displayBounds,
                             acceptsDockShield: acceptsDockShield)
        }
    }

    static func isOverlay(owner: String, layer: Int, bounds: CGRect, displays: [CGRect],
                          acceptsDockShield: Bool) -> Bool {
        // On macOS 27 Dock's shield outlasts WindowManager's active shield during
        // dismissal and would block a separate swipe during the closing animation.
        let windowManagerShield = owner == "WindowManager" && layer == 19
        let legacyDockShield = acceptsDockShield && owner == "Dock" && layer == 20
        guard windowManagerShield || legacyDockShield else { return false }
        let coverage = bounds.insetBy(dx: -1, dy: -1) // Quartz rounds window and display bounds separately.
        return displays.contains { coverage.contains($0) }
    }
}
