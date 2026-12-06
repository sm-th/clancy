import AppKit
import ApplicationServices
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
}

enum FocusResolution {
    case target(CaptureTarget)
    case excluded(String)
    case unavailable
}

@MainActor
final class WindowSampler {
    private struct FocusedWindow: Equatable, Sendable {
        let id: CGWindowID
        let bounds: CGRect
    }

    private struct PreparedCapture {
        let target: CaptureTarget
        let app: NSRunningApplication
        let window: FocusedWindow
        let displayScale: CGFloat?
        let filter: SCContentFilter
        let configuration: SCStreamConfiguration
    }

    private let focusQueue = DispatchQueue(label: "Clancy.window-focus", qos: .userInitiated)
    private var exclusions: Set<String> = []
    private var cached: PreparedCapture?
    private var capturing = false

    init() {}

    func resolve(exclusions: Set<String>) async -> FocusResolution {
        self.exclusions = exclusions
        guard !Task.isCancelled, let app = frontmostApp(), let bundleID = app.bundleIdentifier else {
            cached = nil
            return .unavailable
        }
        guard !exclusions.contains(bundleID) else {
            cached = nil
            return .excluded(bundleID)
        }
        let window = await focusedWindow(pid: app.processIdentifier)
        guard !Task.isCancelled, frontmostApp() == app else {
            cached = nil
            return .unavailable
        }
        guard !self.exclusions.contains(bundleID) else {
            cached = nil
            return .excluded(bundleID)
        }
        guard let window else {
            cached = nil
            return .unavailable
        }
        let target = CaptureTarget(pid: app.processIdentifier, windowID: window.id,
                                   bundleID: bundleID, appName: app.localizedName ?? bundleID)
        if let cached, cached.app != app || cached.target != target || cached.window != window {
            self.cached = nil
        }
        return .target(target)
    }

    func capture(_ target: CaptureTarget, valid: @MainActor () -> Bool) async throws -> CGImage? {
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
            guard let current = await checkedFocus(target, app: app, valid: valid),
                  current == prepared.window, displayScale(at: current.bounds) == prepared.displayScale else {
                cached = nil
                return nil
            }
            cached = prepared.displayScale == nil ? nil : prepared
            return image
        } catch {
            cached = nil
            guard allowed(target, valid: valid), frontmostApp() == app else { return nil }
            throw error
        }
    }

    private func prepare(_ target: CaptureTarget, app: NSRunningApplication,
                         valid: @MainActor () -> Bool) async throws -> PreparedCapture? {
        if cached?.target == target, cached?.app == app {
            guard let window = await checkedFocus(target, app: app, valid: valid) else { return nil }
            if let cached, cached.target == target, cached.app == app, cached.window == window,
               let scale = cached.displayScale, scale == displayScale(at: window.bounds) {
                return cached
            }
        }
        cached = nil
        let content = try await SCShareableContent.current
        guard let source = content.windows.first(where: {
            guard $0.windowID == target.windowID, $0.isOnScreen,
                  let owner = $0.owningApplication else { return false }
            return owner.processID == target.pid && owner.bundleIdentifier == target.bundleID
        }), let window = await checkedFocus(target, app: app, valid: valid),
            Self.sameBounds(source.frame, window.bounds) else { return nil }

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
        !Task.isCancelled && valid() && !exclusions.contains(target.bundleID)
    }

    private func checkedFocus(_ target: CaptureTarget, app: NSRunningApplication,
                              valid: @MainActor () -> Bool) async -> FocusedWindow? {
        guard allowed(target, valid: valid), frontmostApp() == app else { return nil }
        let window = await focusedWindow(pid: target.pid)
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

    private func focusedWindow(pid: pid_t) async -> FocusedWindow? {
        await withCheckedContinuation { continuation in
            focusQueue.async {
                continuation.resume(returning: Self.readFocusedWindow(pid: pid))
            }
        }
    }

    private nonisolated static func readFocusedWindow(pid: pid_t) -> FocusedWindow? {
        let app = AXUIElementCreateApplication(pid)
        var focused: CFTypeRef?
        guard AXUIElementSetMessagingTimeout(app, 0.075) == .success,
              AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &focused) == .success,
              let focused, CFGetTypeID(focused) == AXUIElementGetTypeID() else { return nil }

        let window = focused as! AXUIElement
        let names = [kAXPositionAttribute, kAXSizeAttribute, kAXTitleAttribute, kAXMinimizedAttribute] as CFArray
        var attributes: CFArray?
        guard AXUIElementSetMessagingTimeout(window, 0.075) == .success,
              AXUIElementCopyMultipleAttributeValues(window, names, [], &attributes) == .success,
              let values = attributes as? [AnyObject], values.count == 4,
              CFGetTypeID(values[0]) == AXValueGetTypeID(), CFGetTypeID(values[1]) == AXValueGetTypeID(),
              CFGetTypeID(values[3]) == CFBooleanGetTypeID(), !CFBooleanGetValue((values[3] as! CFBoolean)) else {
            return nil
        }

        var origin = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(values[0] as! AXValue, .cgPoint, &origin),
              AXValueGetValue(values[1] as! AXValue, .cgSize, &size),
              origin.x.isFinite, origin.y.isFinite, size.width.isFinite, size.height.isFinite,
              size.width > 0, size.height > 0,
              let windows = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]] else { return nil }

        // AX has no public window ID. Include offscreen candidates in ambiguity checks so
        // an offscreen focused window cannot silently be replaced by an onscreen sibling.
        let bounds = CGRect(origin: origin, size: size)
        let title = values[2] as? String
        var boundsMatches = 0
        var match: FocusedWindow?
        var titleAgrees = false
        var visible = false
        for entry in windows {
            guard entry[kCGWindowOwnerPID as String] as? pid_t == pid,
                  let dictionary = entry[kCGWindowBounds as String] as? [String: Any],
                  let rect = CGRect(dictionaryRepresentation: dictionary as CFDictionary),
                  sameBounds(rect, bounds) else { continue }
            boundsMatches += 1
            if let title, !title.isEmpty,
               let candidate = entry[kCGWindowName as String] as? String, !candidate.isEmpty {
                guard candidate == title else { continue }
                titleAgrees = true
            }
            // Missing titles cannot disambiguate two otherwise plausible candidates.
            guard match == nil, let id = entry[kCGWindowNumber as String] as? CGWindowID,
                  id != kCGNullWindowID else { return nil }
            match = FocusedWindow(id: id, bounds: rect)
            visible = entry[kCGWindowIsOnscreen as String] as? Bool == true &&
                (entry[kCGWindowAlpha as String] as? CGFloat ?? 0) > 0
        }
        return visible && (boundsMatches == 1 || titleAgrees) ? match : nil
    }

    private nonisolated static func sameBounds(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.minX - b.minX) <= 1 && abs(a.minY - b.minY) <= 1 &&
            abs(a.width - b.width) <= 1 && abs(a.height - b.height) <= 1
    }
}
