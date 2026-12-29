import Foundation

/// A continuous time source for deadlines, including time asleep. Its dates
/// are comparable only to dates from the same clock, never to message dates.
public struct ElapsedClock: Sendable {
    private let origin = ContinuousClock.now
    private let anchor = Date()

    public init() {}

    public var now: Date {
        let elapsed = origin.duration(to: .now).components
        return anchor.addingTimeInterval(Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18)
    }
}
