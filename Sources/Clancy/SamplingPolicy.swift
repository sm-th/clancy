import Foundation

/// Separate scheduling from image comparison. The deadline prevents continuous
/// motion from postponing recognition forever.
struct SamplingPolicy {
    enum Action: Equatable { case recognize, confirm, wait }

    private(set) var lastOCR: TimeInterval?
    private var pendingSince: TimeInterval?
    private var lastMotion: TimeInterval?

    mutating func observe(at now: TimeInterval, moved: Bool, differsFromOCR: Bool, lowPower: Bool) -> Action {
        guard let lastOCR else { return .recognize }
        guard differsFromOCR else {
            pendingSince = nil
            lastMotion = nil
            return .confirm
        }
        if pendingSince == nil { pendingSince = now }
        if moved || lastMotion == nil { lastMotion = now }
        let settle = lowPower ? 0.7 : 0.35
        let minimum = lowPower ? 1.5 : 0.75
        let maximum = lowPower ? 2.5 : 1.5
        guard now - lastOCR >= minimum else { return .wait }
        if now - (lastMotion ?? now) >= settle || now - (pendingSince ?? now) >= maximum {
            return .recognize
        }
        return .wait
    }

    mutating func didRecognize(at now: TimeInterval) {
        lastOCR = now
        pendingSince = nil
        lastMotion = nil
    }
}
