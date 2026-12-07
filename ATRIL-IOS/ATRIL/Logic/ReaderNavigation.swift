import CoreGraphics
import Foundation

/// Pure navigation state for the sheet reader ("latest request wins").
///
/// Every page-turn request moves `targetIndex` immediately (so the indicator and rapid taps stay responsive) and
/// bumps `generation`. A finished load may only be shown if its generation is still the newest one, so loads that
/// complete out of order can never put a wrong page on screen, and superseded work can be dropped.
struct ReaderNavigationState: Equatable {
    let count: Int
    private(set) var displayedIndex: Int
    private(set) var targetIndex: Int
    private(set) var generation: Int = 0

    init(count: Int, index: Int) {
        self.count = max(0, count)
        let clamped = self.count == 0 ? 0 : max(0, min(self.count - 1, index))
        displayedIndex = clamped
        targetIndex = clamped
    }

    var hasPendingTransition: Bool { return displayedIndex != targetIndex }

    /// Returns the new generation, or nil when the request does not change the target (first/last page, empty note).
    mutating func request(delta: Int) -> Int? {
        return request(index: targetIndex + delta)
    }

    mutating func request(index: Int) -> Int? {
        guard count > 0 else { return nil }
        let clamped = max(0, min(count - 1, index))
        guard clamped != targetIndex else { return nil }
        targetIndex = clamped
        generation += 1
        return generation
    }

    /// Marks the page for `generation` as displayed. Returns false (and changes nothing) for stale generations.
    mutating func commit(generation g: Int) -> Bool {
        guard g == generation else { return false }
        displayedIndex = targetIndex
        return true
    }

    static func isLandscape(size: CGSize) -> Bool {
        return size.width > size.height
    }

    /// Swipe navigation is real-gesture gated: portrait only, and never while the page is magnified.
    static func isSwipeEnabled(isLandscape: Bool, isZoomed: Bool) -> Bool {
        return !isLandscape && !isZoomed
    }
}
