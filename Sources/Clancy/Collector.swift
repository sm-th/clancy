import AppKit
import Combine
import CoreGraphics
import Foundation
import OSLog
import ScreenCaptureKit
import ServiceManagement
import UniformTypeIdentifiers

@MainActor
final class Collector: ObservableObject {
    private static let collectionEnabledKey = "collectionEnabled"

    @Published private(set) var enabled: Bool
    @Published private(set) var saveImages: Bool
    @Published private(set) var captureTiming: SamplingPolicy.Timing
    @Published private(set) var status = "Starting"
    let indicator = CaptureIndicator()
    @Published private(set) var lastCaptureWarning: CaptureWarning?
    @Published private(set) var screenRecordingGranted = false
    @Published private(set) var diagnostics = Diagnostics()
    @Published private(set) var archive: HistoryStore?
    @Published private(set) var archiveError: String? {
        didSet { updateCaptureIndicator() }
    }
    @Published private(set) var loginEnabled = false
    @Published private(set) var exclusions: Set<String>
    @Published private(set) var settingsError: String?

    private let defaults = UserDefaults.standard
    private let sampler = WindowSampler()
    private var sampling = SamplingPolicy()
    private var meter = LoadMeter()
    private var totals = Diagnostics()
    private var captureHealth = CaptureHealth()
    private let captureLog = Logger(subsystem: "ai.andysmith.clancy", category: "Capture")
    private var captureLoop: Task<Void, Never>?
    private var meterLoop: Task<Void, Never>?
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []
    private var distributedObservers: [NSObjectProtocol] = []
    private var generation = UUID()
    private var sleeping = false
    private var inactive = false
    private var lockNotice = false

    struct CaptureWarning {
        let issue: CaptureHealth.Issue
        let date: Date
    }

    init() {
        enabled = defaults.bool(forKey: Self.collectionEnabledKey)
        saveImages = defaults.bool(forKey: "saveWindowImages")
        captureTiming = .init(
            focusDelay: defaults.string(forKey: "captureFocusDelay").flatMap(Double.init) ?? 1,
            interval: defaults.string(forKey: "captureInterval").flatMap(Double.init) ?? 1)
        exclusions = Set(defaults.stringArray(forKey: "excludedApps") ?? []).subtracting(WindowSampler.protectedBundleIDs)
    }

    func start() {
        guard captureLoop == nil else { return }
        openArchive()
        refreshLogin()
        refreshPermissions()
        let workspace = NSWorkspace.shared.notificationCenter
        observe(workspace, NSWorkspace.willSleepNotification) { $0.sleeping = true; $0.invalidate() }
        observe(workspace, NSWorkspace.didWakeNotification) { $0.sleeping = false; $0.invalidate() }
        observe(workspace, NSWorkspace.sessionDidResignActiveNotification) { $0.inactive = true; $0.invalidate() }
        observe(workspace, NSWorkspace.sessionDidBecomeActiveNotification) { $0.inactive = false; $0.invalidate() }
        observe(workspace, NSWorkspace.didActivateApplicationNotification) {
            $0.captureHealth.interrupt()
            $0.invalidate()
        }
        observe(.default, NSApplication.didBecomeActiveNotification) {
            $0.refreshLogin()
            $0.refreshPermissions()
        }
        observeLock("com.apple.screenIsLocked", locked: true)
        observeLock("com.apple.screenIsUnlocked", locked: false)
        captureLoop = Task { [weak self] in await self?.collect() }
        meterLoop = Task { [weak self] in await self?.measure() }
    }

    func openArchive() {
        guard archive == nil || archiveError != nil else { return }
        invalidate()
        do {
            let support = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                      appropriateFor: nil, create: true)
            archive = try HistoryStore(url: support.appendingPathComponent("Clancy/history.sqlite3"))
            archiveError = nil
        } catch {
            archiveError = error.localizedDescription
            archive = nil
        }
    }

    func revealArchive() {
        if let archive { NSWorkspace.shared.activateFileViewerSelecting([archive.url]) }
    }

    func setCollectionEnabled(_ enabled: Bool) {
        guard self.enabled != enabled else { return }
        self.enabled = enabled
        defaults.set(enabled, forKey: Self.collectionEnabledKey)
        invalidate()
        if !enabled {
            captureHealth.pause()
        }
        status = enabled ? "Waiting for an active window" : "Paused"
        updateCaptureIndicator()
    }

    func setSaveImages(_ enabled: Bool) {
        guard saveImages != enabled else { return }
        saveImages = enabled
        defaults.set(enabled, forKey: "saveWindowImages")
        invalidate()
    }

    func setCaptureTiming(_ timing: SamplingPolicy.Timing) {
        guard captureTiming != timing else { return }
        captureTiming = timing
        defaults.set(timing.focusDelay, forKey: "captureFocusDelay")
        defaults.set(timing.interval, forKey: "captureInterval")
    }

    func requestScreenPermission() {
        _ = CGRequestScreenCaptureAccess()
        refreshPermissions()
    }

    func refreshPermissions() {
        let granted = CGPreflightScreenCaptureAccess()
        if screenRecordingGranted != granted { screenRecordingGranted = granted }
        updateCaptureIndicator()
    }

    func toggleLogin() {
        settingsError = nil
        let service = SMAppService.mainApp
        do {
            switch service.status {
            case .enabled: try service.unregister()
            case .requiresApproval: SMAppService.openSystemSettingsLoginItems()
            default: try service.register()
            }
        } catch {
            settingsError = error.localizedDescription
        }
        refreshLogin()
    }

    func addExclusion() {
        let picker = NSOpenPanel()
        picker.canChooseDirectories = false
        picker.allowsMultipleSelection = false
        picker.allowedContentTypes = [.applicationBundle]
        picker.prompt = "Exclude"
        picker.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
        guard picker.runModal() == .OK, let url = picker.url,
              let identifier = Bundle(url: url)?.bundleIdentifier else { return }
        guard !WindowSampler.protectedBundleIDs.contains(identifier) else { return }
        exclusions.insert(identifier)
        saveExclusions()
    }

    func removeExclusion(_ bundleID: String) {
        guard !WindowSampler.protectedBundleIDs.contains(bundleID) else { return }
        exclusions.remove(bundleID)
        saveExclusions()
    }

    private func saveExclusions() {
        defaults.set(exclusions.sorted(), forKey: "excludedApps")
        invalidate()
    }

    private func refreshLogin() { loginEnabled = SMAppService.mainApp.status == .enabled }
    private func invalidate() { generation = UUID() }

    private func observe(_ center: NotificationCenter, _ name: Notification.Name,
                         _ action: @escaping @MainActor (Collector) -> Void) {
        let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { if let self { action(self) } }
        }
        observers.append((center, token))
    }

    private func observeLock(_ name: String, locked: Bool) {
        let center = DistributedNotificationCenter.default()
        let token = center.addObserver(forName: Notification.Name(name), object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.lockNotice = locked
                self?.invalidate()
            }
        }
        distributedObservers.append(token)
    }

    private func sessionAvailable() -> Bool {
        guard !sleeping, !inactive, !lockNotice,
              let session = CGSessionCopyCurrentDictionary() as? [String: Any],
              session[kCGSessionOnConsoleKey as String] as? Bool == true else { return false }
        return session["CGSSessionScreenIsLocked"] as? Bool != true
    }

    private struct Episode {
        let id = UUID()
        let target: CaptureTarget
        let generation: UUID
        let windowSeenAt: TimeInterval
        var recognized: FrameSignature?
        var row: Int64?
        var lastWritten = Date.distantPast
        var lastConfirmed: Date?
        var lastOCR: TimeInterval?
    }

    private func collect() async {
        var episode: Episode?
        while !Task.isCancelled {
            if let current = episode, current.generation != generation {
                await finish(current)
                episode = nil
            }
            guard enabled else {
                if let episode { await finish(episode) }
                episode = nil
                setStatus("Paused")
                await delay(1)
                continue
            }
            guard let archive, archiveError == nil else {
                reportCaptureFailure("Archive unavailable")
                await delay(2)
                continue
            }
            guard sessionAvailable() else {
                if let episode { await finish(episode) }
                episode = nil
                captureHealth.interrupt()
                setStatus("Waiting for an unlocked session")
                await delay(1)
                continue
            }
            refreshPermissions()
            if !screenRecordingGranted {
                if let episode { await finish(episode) }
                episode = nil
                reportCaptureFailure("Screen Recording access required")
                await delay(2)
                continue
            }
            recoverCapture()

            let token = generation
            let focus = await sampler.resolve(exclusions: exclusions)
            guard valid(token) else { continue }
            var nextCheck: TimeInterval = 1
            switch focus {
            case let .target(target):
                if episode?.target != target {
                    if let episode { await finish(episode) }
                    guard valid(token), archiveError == nil else { episode = nil; continue }
                    episode = Episode(target: target, generation: token, windowSeenAt: ProcessInfo.processInfo.systemUptime)
                    setStatus("Waiting to capture: \(target.appName)")
                }
                if let current = episode {
                    let now = ProcessInfo.processInfo.systemUptime
                    let readyAt = sampling.nextCaptureAt(windowSeenAt: current.windowSeenAt, timing: captureTiming)
                    if now >= readyAt {
                        episode = await sample(current, in: archive)
                        let nextCapture = sampling.nextCaptureAt(windowSeenAt: current.windowSeenAt, timing: captureTiming)
                        nextCheck = max(0, nextCapture - ProcessInfo.processInfo.systemUptime)
                    } else {
                        nextCheck = readyAt - now
                    }
                }
            case let .excluded(name):
                if let episode { await finish(episode) }
                episode = nil
                captureHealth.interrupt()
                recoverCapture(bundleID: name)
                setStatus("Excluded: \(name)")
            case let .unavailable(reason, bundleID):
                if let episode { await finish(episode) }
                episode = nil
                guard valid(token) else { continue }
                let message = "Waiting for a window: \(reason.rawValue)"
                if let bundleID {
                    reportCaptureFailure(message, bundleID: bundleID)
                } else {
                    captureHealth.interrupt()
                    setStatus(message)
                }
            }
            await delay(min(1, nextCheck))
        }
    }

    private func sample(_ initial: Episode, in archive: HistoryStore) async -> Episode {
        var current = initial
        let token = current.generation
        do {
            let frame = try await capture(current.target, generation: token)
            guard valid(token) else { return current }
            guard let frame else {
                totals.skipped += 1
                reportCaptureFailure("No frame from the foreground window", bundleID: current.target.bundleID)
                return current
            }
            let image = frame.image
            let observed = Date()
            let now = ProcessInfo.processInfo.systemUptime
            totals.samples += 1
            setStatus("Collecting: \(current.target.appName)")
            guard let signature = FrameSignature(image) else {
                totals.skipped += 1
                reportCaptureFailure("Window frame could not be inspected", bundleID: current.target.bundleID)
                return current
            }
            let differs = current.recognized.map {
                signature.materiallyDiffers(from: $0) ||
                    ((now - (current.lastOCR ?? now)) >= 45 && !signature.samePreview(as: $0))
            } ?? true
            if !differs {
                totals.skipped += 1
                if let recognized = current.recognized, signature.samePreview(as: recognized),
                   let row = current.row {
                    current.lastConfirmed = observed
                    if observed.timeIntervalSince(current.lastWritten) >= 15 {
                        do {
                            try await archive.confirm(id: row, at: observed)
                            current.lastWritten = observed
                        } catch {
                            if valid(token) {
                                archiveError = error.localizedDescription
                                reportCaptureFailure("Could not update archive")
                            }
                            return current
                        }
                    }
                }
                if valid(token) { recoverCapture(bundleID: current.target.bundleID) }
                return current
            }
            totals.ocrRuns += 1
            let recognized: RecognizedText
            do {
                recognized = try await ScreenText.recognize(image, windowSize: frame.size)
                totals.ocrSeconds += ProcessInfo.processInfo.systemUptime - now
            } catch {
                totals.ocrSeconds += ProcessInfo.processInfo.systemUptime - now
                totals.ocrFailures += 1
                if valid(token) { reportCaptureFailure("OCR failed; retrying", bundleID: current.target.bundleID) }
                return current
            }
            guard valid(token) else { return current }
            do {
                let id = try await archive.record(episode: current.id, appName: current.target.appName,
                                                  bundleID: current.target.bundleID, text: recognized.text,
                                                  layout: recognized.layout, at: observed,
                                                  image: saveImages ? image : nil)
                if id != 0, id != current.row { totals.recorded += 1 }
                current.row = id == 0 ? nil : id
                current.lastWritten = observed
                current.lastConfirmed = nil
                current.recognized = signature
                current.lastOCR = now
                if valid(token) { recoverCapture(bundleID: current.target.bundleID) }
            } catch {
                archiveError = error.localizedDescription
                if valid(token) { reportCaptureFailure("Could not write to archive") }
            }
        } catch let error as SCStreamError where error.code == .userDeclined {
            if valid(token) {
                reportCaptureFailure("ScreenCaptureKit denied Screen Recording access", bundleID: current.target.bundleID)
            }
        } catch {
            if valid(token) {
                reportCaptureFailure("Window capture unavailable; retrying", bundleID: current.target.bundleID)
            }
        }
        return current
    }

    private func capture(_ target: CaptureTarget, generation token: UUID) async throws -> CapturedFrame? {
        defer { sampling.didFinishCapture(at: ProcessInfo.processInfo.systemUptime) }
        return try await sampler.capture(target, valid: { self.valid(token) })
    }

    private func finish(_ episode: Episode) async {
        guard let archive, archiveError == nil, let row = episode.row,
              let confirmed = episode.lastConfirmed, confirmed > episode.lastWritten else { return }
        do { try await archive.confirm(id: row, at: confirmed) }
        catch { archiveError = error.localizedDescription }
    }

    private func valid(_ token: UUID) -> Bool {
        generation == token && enabled && !Task.isCancelled && sessionAvailable()
    }

    private func setStatus(_ value: String) { if status != value { status = value } }

    private func reportCaptureFailure(_ reason: String, bundleID: String? = nil) {
        setStatus(reason)
        let issue = CaptureHealth.Issue(reason: reason, bundleID: bundleID)
        guard captureHealth.report(issue, at: ProcessInfo.processInfo.systemUptime) else { return }
        lastCaptureWarning = CaptureWarning(issue: issue, date: Date())
        captureLog.error("Capture stalled: \(issue.message, privacy: .public)")
        updateCaptureIndicator()
    }

    private func recoverCapture(bundleID: String? = nil) {
        captureHealth.recovered(bundleID: bundleID)
        updateCaptureIndicator()
    }

    private func updateCaptureIndicator() {
        let state: CaptureIndicator.State
        if !enabled {
            state = .paused
        } else if archiveError != nil {
            state = .archiveUnavailable
        } else if !screenRecordingGranted {
            state = .permissionRequired
        } else if captureHealth.active != nil {
            state = .stalled
        } else {
            state = .enabled
        }
        if indicator.state != state { indicator.state = state }
    }

    private func measure() async {
        var ticks = 0
        while !Task.isCancelled {
            if ticks.isMultiple(of: 3) { totals.storageBytes = await archive?.sizeOnDisk() ?? 0 }
            meter.sample(into: &totals)
            diagnostics = totals
            ticks += 1
            await delay(5)
        }
    }

    private func delay(_ seconds: Double) async { try? await Task.sleep(for: .seconds(seconds)) }
}

@MainActor
final class CaptureIndicator: ObservableObject {
    enum State {
        case paused, enabled, permissionRequired, archiveUnavailable, stalled
    }

    @Published fileprivate(set) var state = State.paused
}
