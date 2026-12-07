import Foundation

struct SamplingPolicy {
    struct Timing: Equatable {
        static let focusDelayRange: ClosedRange<TimeInterval> = 0...30
        static let intervalRange: ClosedRange<TimeInterval> = 1...30

        let focusDelay: TimeInterval
        let interval: TimeInterval

        init(focusDelay: TimeInterval = 1, interval: TimeInterval = 1) {
            self.focusDelay = focusDelay.isFinite ? min(max(focusDelay, Self.focusDelayRange.lowerBound),
                                                       Self.focusDelayRange.upperBound) : 1
            self.interval = interval.isFinite ? min(max(interval, Self.intervalRange.lowerBound),
                                                   Self.intervalRange.upperBound) : 1
        }
    }

    private var lastCaptureEndedAt: TimeInterval?

    func nextCaptureAt(windowSeenAt: TimeInterval, timing: Timing) -> TimeInterval {
        let focusReadyAt = windowSeenAt + timing.focusDelay
        guard let lastCaptureEndedAt else { return focusReadyAt }
        return max(focusReadyAt, lastCaptureEndedAt + timing.interval)
    }

    mutating func didFinishCapture(at now: TimeInterval) {
        lastCaptureEndedAt = now
    }
}
