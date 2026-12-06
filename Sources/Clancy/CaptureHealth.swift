import Foundation

struct CaptureHealth {
    struct Issue: Equatable {
        let reason: String
        let bundleID: String?

        var message: String {
            if let bundleID { return "\(bundleID): \(reason)" }
            return reason
        }
    }

    private(set) var active: Issue?
    private var pending: (bundleID: String?, since: TimeInterval)?

    // Use uptime: wall-clock corrections must not interrupt or hasten an alert.
    mutating func report(_ issue: Issue, at uptime: TimeInterval) -> Bool {
        guard let pending, pending.bundleID == issue.bundleID else {
            pending = (issue.bundleID, uptime)
            return false
        }
        guard uptime - pending.since >= 5 else { return false }
        if let active, active.bundleID == issue.bundleID { return false }
        active = issue
        return true
    }

    mutating func recovered(bundleID: String?) {
        if let pending, pending.bundleID == bundleID { self.pending = nil }
        if let active, active.bundleID == bundleID { self.active = nil }
    }

    mutating func interrupt() { pending = nil }

    mutating func pause() {
        interrupt()
        active = nil
    }
}
