import AppKit
import CoreGraphics
import ScreenCaptureKit

struct CaptureTarget: Equatable, Sendable {
    let pid: pid_t
    let windowID: CGWindowID
    let bundleID: String
    let appName: String

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.pid == rhs.pid && lhs.windowID == rhs.windowID && lhs.bundleID == rhs.bundleID
    }

    func matchesSource(id: CGWindowID, pid: pid_t, bundleID: String) -> Bool {
        windowID == id && self.pid == pid && self.bundleID == bundleID
    }
}

enum FocusResolution {
    case target(CaptureTarget)
    case excluded(String)
    case unavailable(WindowFocusFailure, bundleID: String?)
}

enum WindowFocusFailure: String, Error {
    case noForegroundApp = "No foreground app"
    case focusChanged = "Foreground app changed"
    case noVisibleWindow = "No visible normal window for the foreground app"
}

struct CapturedFrame {
    let image: CGImage
    /// The captured window in points; the image may be downscaled from it.
    let size: CGSize
}

@MainActor
final class WindowSampler {
    struct ForegroundWindow: Equatable, Sendable {
        let id: CGWindowID
        let bounds: CGRect
    }

    private struct PreparedCapture {
        let target: CaptureTarget
        let app: NSRunningApplication
        let window: ForegroundWindow
        let displayScale: CGFloat?
        let filter: SCContentFilter
        let configuration: SCStreamConfiguration
    }

    nonisolated static let protectedBundleIDs: Set<String> = [
        "com.apple.Passwords", "com.apple.keychainaccess",
        "com.1password.1password", "com.agilebits.onepassword7",
        "com.agilebits.onepassword-osx", "com.agilebits.onepassword-osx-helper",
        "com.bitwarden.desktop", "org.keepassxc.keepassxc",
    ]

    private let focusQueue = DispatchQueue(label: "Clancy.window-focus", qos: .userInitiated)
    private var exclusions: Set<String> = []
    private var cached: PreparedCapture?
    private var capturing = false

    init() {}

    func resolve(exclusions: Set<String>) async -> FocusResolution {
        self.exclusions = exclusions
        guard !Task.isCancelled, let app = frontmostApp(), let bundleID = app.bundleIdentifier else {
            cached = nil
            return .unavailable(.noForegroundApp, bundleID: nil)
        }
        guard !Self.isExcluded(bundleID, in: exclusions) else {
            cached = nil
            return .excluded(bundleID)
        }
        let window = await foregroundWindow(pid: app.processIdentifier)
        guard !Task.isCancelled, frontmostApp() == app else {
            cached = nil
            return .unavailable(.focusChanged, bundleID: nil)
        }
        guard !Self.isExcluded(bundleID, in: self.exclusions) else {
            cached = nil
            return .excluded(bundleID)
        }
        guard let window else {
            cached = nil
            // Menu bar agents such as Control Center become frontmost while their panels are open
            // but never own a normal window. Nothing is lost there, so it is not a capture failure.
            let attributable = app.activationPolicy == .regular
            return .unavailable(.noVisibleWindow, bundleID: attributable ? bundleID : nil)
        }
        let target = CaptureTarget(pid: app.processIdentifier, windowID: window.id,
                                   bundleID: bundleID, appName: app.localizedName ?? bundleID)
        if let cached, cached.app != app || cached.target != target || cached.window != window {
            self.cached = nil
        }
        return .target(target)
    }

    func capture(_ target: CaptureTarget, valid: @MainActor () -> Bool) async throws -> CapturedFrame? {
        guard !capturing else { return nil }
        guard let app = frontmostApp(), app.processIdentifier == target.pid,
              app.bundleIdentifier == target.bundleID, allowed(target, valid: valid) else {
            cached = nil
            return nil
        }
        capturing = true
        defer { capturing = false }

        do {
            guard let prepared = try await prepare(target, app: app, valid: valid),
                  allowed(target, valid: valid), frontmostApp() == app else {
                cached = nil
                return nil
            }
            let image = try await SCScreenshotManager.captureImage(contentFilter: prepared.filter,
                                                                   configuration: prepared.configuration)
            guard let current = await checkedWindow(target, app: app, valid: valid),
                  current == prepared.window, displayScale(at: current.bounds) == prepared.displayScale else {
                cached = nil
                return nil
            }
            cached = prepared.displayScale == nil ? nil : prepared
            return CapturedFrame(image: image, size: prepared.filter.contentRect.size)
        } catch {
            cached = nil
            guard allowed(target, valid: valid), frontmostApp() == app else { return nil }
            throw error
        }
    }

    private func prepare(_ target: CaptureTarget, app: NSRunningApplication,
                         valid: @MainActor () -> Bool) async throws -> PreparedCapture? {
        if cached?.target == target, cached?.app == app {
            guard let window = await checkedWindow(target, app: app, valid: valid) else { return nil }
            if let cached, cached.target == target, cached.app == app, cached.window == window,
               let scale = cached.displayScale, scale == displayScale(at: window.bounds) {
                return cached
            }
        }
        cached = nil
        let content = try await SCShareableContent.current
        guard let source = content.windows.first(where: {
            guard $0.isOnScreen, $0.windowLayer == Int(CGWindowLevelForKey(.normalWindow)),
                  let owner = $0.owningApplication else { return false }
            return target.matchesSource(id: $0.windowID, pid: owner.processID, bundleID: owner.bundleIdentifier)
        }), let window = await checkedWindow(target, app: app, valid: valid) else { return nil }

        let filter = SCContentFilter(desktopIndependentWindow: source)
        let size = filter.contentRect.size
        let nativeScale = CGFloat(filter.pointPixelScale)
        guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0,
              nativeScale.isFinite, nativeScale > 0 else { return nil }
        let scale = min(nativeScale, 1920 / max(size.width, size.height))
        let width = Int((size.width * scale).rounded(.down))
        let height = Int((size.height * scale).rounded(.down))
        guard width > 0, height > 0 else { return nil }

        let configuration = SCStreamConfiguration()
        configuration.width = width
        configuration.height = height
        configuration.scalesToFit = true
        configuration.showsCursor = false
        configuration.ignoreShadowsSingleWindow = true
        configuration.includeChildWindows = false
        configuration.capturesAudio = false
        configuration.captureMicrophone = false
        return PreparedCapture(target: target, app: app, window: window,
                               displayScale: displayScale(at: window.bounds), filter: filter,
                               configuration: configuration)
    }

    private func frontmostApp() -> NSRunningApplication? {
        guard let app = NSWorkspace.shared.frontmostApplication,
              app.processIdentifier > 0, app.processIdentifier != ProcessInfo.processInfo.processIdentifier,
              !app.isHidden, !app.isTerminated, let bundleID = app.bundleIdentifier,
              !bundleID.isEmpty, bundleID != Bundle.main.bundleIdentifier else { return nil }
        return app
    }

    private func allowed(_ target: CaptureTarget, valid: @MainActor () -> Bool) -> Bool {
        !Task.isCancelled && valid() && !Self.isExcluded(target.bundleID, in: exclusions)
    }

    nonisolated static func isExcluded(_ bundleID: String, in exclusions: Set<String>) -> Bool {
        protectedBundleIDs.contains(bundleID) || exclusions.contains(bundleID)
    }

    private func checkedWindow(_ target: CaptureTarget, app: NSRunningApplication,
                               valid: @MainActor () -> Bool) async -> ForegroundWindow? {
        guard allowed(target, valid: valid), frontmostApp() == app else { return nil }
        let window = await foregroundWindow(pid: target.pid)
        guard allowed(target, valid: valid), frontmostApp() == app,
              let window, window.id == target.windowID else { return nil }
        return window
    }

    private func displayScale(at bounds: CGRect) -> CGFloat? {
        let screens = NSScreen.screens
        guard let primary = screens.first else { return nil }
        // Window Server and AppKit use opposite vertical axes.
        let appKitBounds = CGRect(x: bounds.minX, y: primary.frame.maxY - bounds.maxY,
                                  width: bounds.width, height: bounds.height)
        var scale: CGFloat?
        for screen in screens where screen.frame.intersects(appKitBounds) {
            let backingScale = screen.backingScaleFactor
            if let scale, scale != backingScale { return nil }
            scale = backingScale
        }
        return scale
    }

    private func foregroundWindow(pid: pid_t) async -> ForegroundWindow? {
        await withCheckedContinuation { continuation in
            focusQueue.async {
                let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                    as? [[String: Any]]
                continuation.resume(returning: Self.firstWindow(ownedBy: pid, in: windows ?? []))
            }
        }
    }

    // Core Graphics supplies onscreen windows in front-to-back order. Never select a
    // window owned by another process, regardless of its position or title.
    nonisolated static func firstWindow(ownedBy pid: pid_t, in windows: [[String: Any]]) -> ForegroundWindow? {
        let normalLevel = Int(CGWindowLevelForKey(.normalWindow))
        for record in windows {
            guard record[kCGWindowOwnerPID as String] as? pid_t == pid,
                  record[kCGWindowLayer as String] as? Int == normalLevel,
                  record[kCGWindowIsOnscreen as String] as? Bool == true,
                  (record[kCGWindowAlpha as String] as? CGFloat ?? 0) > 0 else { continue }
            guard let id = record[kCGWindowNumber as String] as? CGWindowID, id != kCGNullWindowID,
                  let dictionary = record[kCGWindowBounds as String] as? [String: Any],
                  let bounds = CGRect(dictionaryRepresentation: dictionary as CFDictionary),
                  bounds.minX.isFinite, bounds.minY.isFinite, bounds.width.isFinite, bounds.height.isFinite,
                  bounds.width > 0, bounds.height > 0 else { return nil }
            return ForegroundWindow(id: id, bounds: bounds)
        }
        return nil
    }
}
