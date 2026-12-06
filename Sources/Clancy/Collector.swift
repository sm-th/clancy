import AppKit
import ApplicationServices
import Combine
import CoreGraphics
import Foundation
import OSLog
import ScreenCaptureKit
import ServiceManagement
import UniformTypeIdentifiers

struct CapturePermissions: Equatable {
    let screenRecording: Bool
    let accessibility: Bool

    var blocker: String? {
        switch (screenRecording, accessibility) {
        case (true, true): nil
        case (false, true): "Screen Recording access required"
        case (true, false): "Accessibility access required"
        case (false, false): "Screen Recording and Accessibility access required"
        }
    }
}

@MainActor
final class Collector: ObservableObject {
    static let collectionEnabledKey = "collectionEnabled"

    @Published private(set) var enabled: Bool
    @Published private(set) var saveImages: Bool
    @Published private(set) var status = "Starting"
    @Published private(set) var captureWarningActive = false
    @Published private(set) var lastCaptureWarning: CaptureWarning?
    @Published private(set) var permissions = CapturePermissions(screenRecording: false, accessibility: false)
    @Published private(set) var diagnostics = Diagnostics()
    @Published private(set) var archive: HistoryStore?
    @Published private(set) var archiveError: String?
    @Published private(set) var loginEnabled = false
    @Published private(set) var exclusions: Set<String>
    @Published private(set) var settingsError: String?

    private let defaults = UserDefaults.standard
    private let sampler = WindowSampler()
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

    private static let initialExclusions: Set<String> = [
        "com.apple.Passwords", "com.apple.keychainaccess", "com.agilebits.onepassword7",
        "com.1password.1password", "com.bitwarden.desktop", "org.keepassxc.keepassxc",
    ]

    init() {
        enabled = defaults.bool(forKey: Self.collectionEnabledKey)
        saveImages = defaults.bool(forKey: "saveWindowImages")
        exclusions = defaults.stringArray(forKey: "excludedApps").map { Set($0) } ?? Self.initialExclusions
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
            updateCaptureWarning()
        }
        status = enabled ? "Waiting for an active window" : "Paused"
    }

    func setSaveImages(_ enabled: Bool) {
        guard saveImages != enabled else { return }
        saveImages = enabled
        defaults.set(enabled, forKey: "saveWindowImages")
        invalidate()
    }

    func requestScreenPermission() {
        _ = CGRequestScreenCaptureAccess()
        refreshPermissions()
    }

    func requestAccessibilityPermission() {
        let prompt = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([prompt: true] as CFDictionary)
        refreshPermissions()
    }

    func refreshPermissions() {
        let current = CapturePermissions(screenRecording: CGPreflightScreenCaptureAccess(),
                                         accessibility: AXIsProcessTrusted())
        if permissions != current { permissions = current }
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
        exclusions.insert(identifier)
        saveExclusions()
    }

    func removeExclusion(_ bundleID: String) {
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

    private var conserve: Bool {
        ProcessInfo.processInfo.isLowPowerModeEnabled || ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue
    }

    private struct Episode {
        let id = UUID()
        let target: CaptureTarget
        let generation: UUID
        var policy = SamplingPolicy()
        var previous: FrameSignature?
        var recognized: FrameSignature?
        var row: Int64?
        var lastWritten = Date.distantPast
        var lastConfirmed: Date?
        var lastAttempt: TimeInterval?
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
            if let blocker = permissions.blocker {
                if let episode { await finish(episode) }
                episode = nil
                reportCaptureFailure(blocker)
                await delay(2)
                continue
            }
            recoverCapture()

            let token = generation
            let focus = await sampler.resolve(exclusions: exclusions)
            guard valid(token) else { continue }
            switch focus {
            case let .target(target):
                if episode?.target != target {
                    if let episode { await finish(episode) }
                    guard valid(token), archiveError == nil else { episode = nil; continue }
                    episode = Episode(target: target, generation: token)
                }
                if let current = episode { episode = await sample(current, in: archive) }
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
            let stationary = episode?.policy.lastOCR.map { ProcessInfo.processInfo.systemUptime - $0 > 15 } ?? false
            await delay(conserve ? (stationary ? 1.5 : 0.8) : (stationary ? 0.9 : 0.35))
        }
    }

    private func sample(_ initial: Episode, in archive: HistoryStore) async -> Episode {
        var current = initial
        let token = current.generation
        do {
            let image = try await sampler.capture(current.target, valid: { self.valid(token) })
            guard valid(token) else { return current }
            guard let image else {
                totals.skipped += 1
                reportCaptureFailure("No frame from the focused window", bundleID: current.target.bundleID)
                return current
            }
            let observed = Date()
            let now = ProcessInfo.processInfo.systemUptime
            totals.samples += 1
            setStatus("Collecting: \(current.target.appName)")
            guard let signature = FrameSignature(image) else {
                totals.skipped += 1
                reportCaptureFailure("Window frame could not be inspected", bundleID: current.target.bundleID)
                return current
            }
            let previous = current.previous
            current.previous = signature
            let differs = current.recognized.map {
                signature.materiallyDiffers(from: $0) ||
                    ((now - (current.policy.lastOCR ?? now)) >= 45 && !signature.samePreview(as: $0))
            } ?? true
            let action = current.policy.observe(at: now,
                moved: previous.map { signature.materiallyDiffers(from: $0) } ?? true,
                differsFromOCR: differs, lowPower: conserve)
            if action != .recognize {
                totals.skipped += 1
                if action == .confirm, let recognized = current.recognized, signature.samePreview(as: recognized),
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
                if action == .confirm, valid(token) { recoverCapture(bundleID: current.target.bundleID) }
                return current
            }
            if let attempt = current.lastAttempt, now - attempt < 1 { return current }
            current.lastAttempt = now
            totals.ocrRuns += 1
            let text: String
            do {
                text = try await ScreenText.recognize(image)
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
                                                  bundleID: current.target.bundleID, text: text, at: observed,
                                                  image: saveImages ? image : nil)
                if id != 0, id != current.row { totals.recorded += 1 }
                current.row = id == 0 ? nil : id
                current.lastWritten = observed
                current.lastConfirmed = nil
                current.recognized = signature
                current.policy.didRecognize(at: now)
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
        updateCaptureWarning()
    }

    private func recoverCapture(bundleID: String? = nil) {
        captureHealth.recovered(bundleID: bundleID)
        updateCaptureWarning()
    }

    private func updateCaptureWarning() {
        let active = captureHealth.active != nil
        if captureWarningActive != active { captureWarningActive = active }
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
