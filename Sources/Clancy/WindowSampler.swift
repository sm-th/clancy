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
    case unavailable(WindowFocusFailure)
}

enum WindowFocusFailure: String, Error {
    case noForegroundApp = "No foreground app"
    case focusChanged = "Foreground app changed"
    case noFocusedWindow = "Accessibility did not return a focused window"
    case unreadableWindow = "Accessibility window attributes unavailable"
    case minimized = "Focused window is minimized"
    case noWindowList = "Window Server list unavailable"
    case noMatchingBounds = "No window matches the focused bounds"
    case titleMismatch = "Accessibility and Window Server titles differ"
    case ambiguous = "Multiple windows match the focus"
    case invalidWindowID = "Matching window has no valid ID"
    case notVisible = "Matching window is not visible"
}

@MainActor
final class WindowSampler {
    struct FocusedWindow: Equatable, Sendable {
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
            return .unavailable(.noForegroundApp)
        }
        guard !exclusions.contains(bundleID) else {
            cached = nil
            return .excluded(bundleID)
        }
        let resolution = await focusedWindow(pid: app.processIdentifier, bundleID: bundleID)
        guard !Task.isCancelled, frontmostApp() == app else {
            cached = nil
            return .unavailable(.focusChanged)
        }
        guard !self.exclusions.contains(bundleID) else {
            cached = nil
            return .excluded(bundleID)
        }
        let window: FocusedWindow
        switch resolution {
        case let .success(focused): window = focused
        case let .failure(reason):
            cached = nil
            return .unavailable(reason)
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
        let resolution = await focusedWindow(pid: target.pid, bundleID: target.bundleID)
        guard allowed(target, valid: valid), frontmostApp() == app,
              case let .success(window) = resolution, window.id == target.windowID else { return nil }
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

    private func focusedWindow(pid: pid_t, bundleID: String) async -> Result<FocusedWindow, WindowFocusFailure> {
        await withCheckedContinuation { continuation in
            focusQueue.async {
                continuation.resume(returning: Self.readFocusedWindow(pid: pid, bundleID: bundleID))
            }
        }
    }

    private nonisolated static func readFocusedWindow(pid: pid_t, bundleID: String)
        -> Result<FocusedWindow, WindowFocusFailure> {
        let app = AXUIElementCreateApplication(pid)
        var focused: CFTypeRef?
        guard AXUIElementSetMessagingTimeout(app, 0.075) == .success,
              AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &focused) == .success,
              let focused, CFGetTypeID(focused) == AXUIElementGetTypeID() else { return .failure(.noFocusedWindow) }

        let window = focused as! AXUIElement
        let names = [kAXPositionAttribute, kAXSizeAttribute, kAXTitleAttribute, kAXMinimizedAttribute] as CFArray
        var attributes: CFArray?
        guard AXUIElementSetMessagingTimeout(window, 0.075) == .success,
              AXUIElementCopyMultipleAttributeValues(window, names, [], &attributes) == .success,
              let values = attributes as? [AnyObject], values.count == 4,
              CFGetTypeID(values[0]) == AXValueGetTypeID(), CFGetTypeID(values[1]) == AXValueGetTypeID(),
              CFGetTypeID(values[3]) == CFBooleanGetTypeID() else { return .failure(.unreadableWindow) }
        guard !CFBooleanGetValue(values[3] as! CFBoolean) else { return .failure(.minimized) }

        var origin = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(values[0] as! AXValue, .cgPoint, &origin),
              AXValueGetValue(values[1] as! AXValue, .cgSize, &size),
              origin.x.isFinite, origin.y.isFinite, size.width.isFinite, size.height.isFinite,
              size.width > 0, size.height > 0 else { return .failure(.unreadableWindow) }
        guard let windows = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]] else { return .failure(.noWindowList) }
        return matchFocusedWindow(pid: pid, bundleID: bundleID, bounds: CGRect(origin: origin, size: size),
                                  title: values[2] as? String, windows: windows)
    }

    nonisolated static func matchFocusedWindow(pid: pid_t, bundleID: String, bounds: CGRect,
                                               title: String?, windows: [[String: Any]])
        -> Result<FocusedWindow, WindowFocusFailure> {
        // AX has no public window ID. Include offscreen candidates in ambiguity checks so
        // an offscreen focused window cannot silently be replaced by an onscreen sibling.
        var boundsMatches = 0
        var match: (index: Int, bounds: CGRect)?
        var chromeMismatch: (index: Int, bounds: CGRect, title: String)?
        var titleAgrees = false
        for (index, entry) in windows.enumerated() {
            guard entry[kCGWindowOwnerPID as String] as? pid_t == pid,
                  let dictionary = entry[kCGWindowBounds as String] as? [String: Any],
                  let rect = CGRect(dictionaryRepresentation: dictionary as CFDictionary),
                  sameBounds(rect, bounds) else { continue }
            boundsMatches += 1
            if let title, !title.isEmpty,
               let candidate = entry[kCGWindowName as String] as? String, !candidate.isEmpty {
                if candidate != title {
                    if boundsMatches == 1 && bundleID == "com.google.Chrome" {
                        chromeMismatch = (index, rect, candidate)
                    }
                    continue
                }
                titleAgrees = true
            }
            // Missing titles cannot disambiguate two otherwise plausible candidates.
            guard match == nil else { return .failure(.ambiguous) }
            match = (index, rect)
        }
        guard boundsMatches > 0 else { return .failure(.noMatchingBounds) }
        // A title with Chrome's suffix removed is not evidence for choosing among siblings.
        guard boundsMatches == 1 || titleAgrees else { return .failure(.ambiguous) }
        if match == nil, let title, let chromeMismatch, chromeTitleMatches(title, chromeMismatch.title) {
            match = (chromeMismatch.index, chromeMismatch.bounds)
        }
        guard let match else { return .failure(.titleMismatch) }
        let entry = windows[match.index]
        guard let id = entry[kCGWindowNumber as String] as? CGWindowID,
              id != kCGNullWindowID else { return .failure(.invalidWindowID) }
        guard entry[kCGWindowIsOnscreen as String] as? Bool == true,
              (entry[kCGWindowAlpha as String] as? CGFloat ?? 0) > 0 else { return .failure(.notVisible) }
        return .success(FocusedWindow(id: id, bounds: match.bounds))
    }

    private nonisolated static func chromeTitleMatches(_ axTitle: String, _ windowTitle: String) -> Bool {
        // Chrome's AX title may append its brand and the active profile to the Window Server title.
        let brand = " - Google Chrome"
        guard axTitle.hasPrefix(windowTitle) else { return false }
        var suffix = axTitle.dropFirst(windowTitle.count)
        if !windowTitle.hasSuffix(brand) {
            guard suffix.hasPrefix(brand) else { return false }
            suffix = suffix.dropFirst(brand.count)
            if suffix.isEmpty { return true }
        }
        return (suffix.hasPrefix(" - ") || suffix.hasPrefix(" \u{2013} ")) && !suffix.dropFirst(3).isEmpty
    }

    private nonisolated static func sameBounds(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.minX - b.minX) <= 1 && abs(a.minY - b.minY) <= 1 &&
            abs(a.width - b.width) <= 1 && abs(a.height - b.height) <= 1
    }
}
