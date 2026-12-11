import AppKit
import SwiftUI

@MainActor
final class ClancyDelegate: NSObject, NSApplicationDelegate {
    let collector = Collector()

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        collector.start()
    }
}

@main
@MainActor
struct ClancyApp: App {
    @NSApplicationDelegateAdaptor(ClancyDelegate.self) private var delegate

    var body: some Scene {
        CaptureMenu(collector: delegate.collector, indicator: delegate.collector.indicator)
        Window("Clancy History", id: "history") {
            HistoryView(collector: delegate.collector)
        }
        .defaultSize(width: 800, height: 480)
        .defaultLaunchBehavior(.suppressed)
        Window("Clancy Diagnostics", id: "diagnostics") {
            DiagnosticsView(collector: delegate.collector)
        }
        .defaultSize(width: 490, height: 580)
        .defaultLaunchBehavior(.suppressed)
        Window("Clancy Exclusions", id: "exclusions") {
            ExclusionsView(collector: delegate.collector)
        }
        .defaultSize(width: 500, height: 360)
        .defaultLaunchBehavior(.suppressed)
    }
}

private struct CaptureMenu: Scene {
    let collector: Collector
    @ObservedObject var indicator: CaptureIndicator

    var body: some Scene {
        let state = indicator.state
        MenuBarExtra("Clancy: \(state.menuTitle)", systemImage: state.symbol) {
            StatusMenu(collector: collector, state: state)
        }
    }
}

private extension CaptureIndicator.State {
    var menuTitle: String {
        switch self {
        case .paused: "Collection paused"
        case .enabled: "Collection enabled"
        case .permissionRequired: "Screen Recording access required"
        case .archiveUnavailable: "Archive unavailable"
        case .stalled: "Capture stalled — see Diagnostics"
        }
    }

    var symbol: String {
        switch self {
        case .paused: "pause.circle"
        case .enabled: "text.viewfinder"
        case .permissionRequired, .archiveUnavailable, .stalled: "exclamationmark.triangle"
        }
    }
}

private struct StatusMenu: View {
    let collector: Collector
    let state: CaptureIndicator.State
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Text(state.menuTitle)
        Button(state == .paused ? "Enable Collection" : "Pause Collection") {
            collector.setCollectionEnabled(!collector.enabled)
        }
        Button("History...") { show("history") }
        Button("Diagnostics...") { show("diagnostics") }
        Button("Excluded Apps...") { show("exclusions") }
        Divider()
        Button("Grant Screen Recording", action: collector.requestScreenPermission)
        Divider()
        Button("Quit Clancy") { NSApp.terminate(nil) }.keyboardShortcut("q")
    }

    private func show(_ window: String) {
        openWindow(id: window)
        NSApp.activate(ignoringOtherApps: true)
    }
}

private struct HistoryView: View {
    @ObservedObject var collector: Collector
    @State private var query = ""
    @State private var readings: [Reading] = []
    @State private var selection: Int64?
    @State private var error: String?
    @State private var confirmDelete = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                TextField("Search words or phrases", text: $query).textFieldStyle(.roundedBorder)
                Button("Refresh") { Task { await reload(query: query) } }
            }
            if let message = error ?? collector.archiveError {
                Text(message).foregroundStyle(.red).textSelection(.enabled)
            }
            HSplitView {
                List(readings, selection: $selection) { reading in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(reading.appName).font(.headline)
                        Text(reading.text.isEmpty ? "Image only" : reading.text).lineLimit(2)
                        Text(reading.firstSeen.formatted(date: .abbreviated, time: .standard))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    .tag(reading.id)
                }
                .frame(minWidth: 240)
                if let reading = readings.first(where: { $0.id == selection }) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(reading.appName).font(.title2)
                        Text("First seen: \(reading.firstSeen.formatted())")
                        Text("Last confirmed: \(reading.lastSeen.formatted())")
                        ScrollView {
                            VStack(alignment: .leading, spacing: 12) {
                                if let archive = collector.archive {
                                    SavedWindowImage(archive: archive, readingID: reading.id).id(reading.id)
                                }
                                if let layout = reading.layout, !layout.lines.isEmpty {
                                    ScreenLayoutView(layout: layout)
                                }
                                if !reading.text.isEmpty {
                                    Text(reading.text).textSelection(.enabled)
                                }
                            }.frame(maxWidth: .infinity, alignment: .leading)
                        }
                        Button("Delete Observation", role: .destructive) { confirmDelete = true }
                    }
                    .padding(8).frame(minWidth: 320)
                } else {
                    Text(readings.isEmpty ? "No observations found." : "Select an observation.")
                        .foregroundStyle(.secondary).frame(minWidth: 320, maxWidth: .infinity)
                }
            }
            Text("Up to 100 observations. Refresh to see new entries.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding()
        .task(id: query) {
            let requested = query
            if !requested.isEmpty { try? await Task.sleep(for: .milliseconds(180)) }
            if !Task.isCancelled { await reload(query: requested) }
        }
        .confirmationDialog("Delete this observation from local history?", isPresented: $confirmDelete) {
            Button("Delete", role: .destructive) {
                guard let id = selection, let archive = collector.archive else { return }
                Task {
                    do {
                        try await archive.delete(id: id)
                        await reload(query: query)
                    } catch { self.error = error.localizedDescription }
                }
            }
        }
    }

    @MainActor
    private func reload(query requested: String) async {
        guard let archive = collector.archive else { return }
        do {
            let items = try await archive.recent(query: requested)
            guard !Task.isCancelled, query == requested else { return }
            readings = items
            error = nil
            if let selection, !items.contains(where: { $0.id == selection }) { self.selection = nil }
        } catch {
            if !Task.isCancelled, query == requested { self.error = error.localizedDescription }
        }
    }
}

private struct SavedWindowImage: View {
    let archive: HistoryStore
    let readingID: Int64
    @State private var image: NSImage?
    @State private var message: String?

    var body: some View {
        Group {
            if let image {
                Image(nsImage: image).resizable().scaledToFit().accessibilityLabel("Saved window image")
            } else if let message {
                Text(message).font(.caption).foregroundStyle(.secondary)
            }
        }
        .task {
            do {
                let data = try await archive.preview(id: readingID)
                guard !Task.isCancelled else { return }
                image = data.flatMap { NSImage(data: $0) }
                message = image == nil ? "No saved image" : nil
            } catch {
                if !Task.isCancelled { message = error.localizedDescription }
            }
        }
    }
}

/// Recognized lines drawn where they were in the window, scaled to the available width.
/// Faint lines had low OCR confidence.
private struct ScreenLayoutView: View {
    let layout: ScreenLayout

    var body: some View {
        GeometryReader { geometry in
            let scale = geometry.size.width / CGFloat(max(layout.w, 1))
            ZStack(alignment: .topLeading) {
                ForEach(Array(layout.lines.enumerated()), id: \.offset) { _, line in
                    Text(line.t)
                        .font(.system(size: max(4, CGFloat(line.h) * scale * 0.8)))
                        .lineLimit(1)
                        .minimumScaleFactor(0.2)
                        .frame(width: max(1, CGFloat(line.w) * scale), height: max(1, CGFloat(line.h) * scale),
                               alignment: .leading)
                        .offset(x: CGFloat(line.x) * scale, y: CGFloat(line.y) * scale)
                        .opacity(line.c < 50 ? 0.45 : 1)
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height, alignment: .topLeading)
        }
        .aspectRatio(CGFloat(max(layout.w, 1)) / CGFloat(max(layout.h, 1)), contentMode: .fit)
        .background(Color(nsColor: .textBackgroundColor))
        .overlay(Rectangle().stroke(Color(nsColor: .separatorColor)))
        .clipped()
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Recognized text laid out as in the window")
    }
}

private struct DiagnosticsView: View {
    @ObservedObject var collector: Collector

    private var focusDelay: Binding<TimeInterval> {
        Binding(get: { collector.captureTiming.focusDelay }, set: { seconds in
            collector.setCaptureTiming(.init(focusDelay: seconds, interval: collector.captureTiming.interval))
        })
    }

    private var captureInterval: Binding<TimeInterval> {
        Binding(get: { collector.captureTiming.interval }, set: { seconds in
            collector.setCaptureTiming(.init(focusDelay: collector.captureTiming.focusDelay, interval: seconds))
        })
    }

    var body: some View {
        let d = collector.diagnostics
        Form {
            Section("Clancy Process") {
                LabeledContent("CPU (recent sample)", value: displayCPU(d.cpu))
                LabeledContent("Resident memory", value: d.memoryBytes.map(displayBytes) ?? "Unavailable")
                LabeledContent("Database, WAL and SHM", value: displayBytes(d.storageBytes))
            }
            Section("Permissions for This Copy") {
                LabeledContent("Screen Recording", value: collector.screenRecordingGranted ? "Granted" : "Not granted")
                if !collector.screenRecordingGranted {
                    Text("If Settings already shows Clancy as allowed, it may list an older build. Quit Clancy, remove its stale entry under Privacy & Security, add the current Clancy.app, and reopen it.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Button("Recheck Permissions", action: collector.refreshPermissions)
            }
            Section("Capture and OCR") {
                LabeledContent("Status", value: collector.status)
                if let warning = collector.lastCaptureWarning {
                    LabeledContent("Last warning") {
                        VStack(alignment: .trailing) {
                            Text(warning.issue.message).textSelection(.enabled)
                            Text(warning.date, format: .dateTime.hour().minute().second())
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                LabeledContent("Screenshots inspected", value: d.samples.formatted())
                LabeledContent("Collection enabled", value: collector.enabled ? "Yes" : "No")
                LabeledContent("Samples skipped before OCR", value: d.skipped.formatted())
                LabeledContent("OCR attempts", value: d.ocrRuns.formatted())
                LabeledContent("OCR failures", value: d.ocrFailures.formatted())
                LabeledContent("OCR/min (recent)", value: d.ocrPerMinute?.formatted() ?? "Collecting samples")
                LabeledContent("Average OCR time", value: d.averageOCR.map { "\(Int(($0 * 1_000).rounded())) ms" } ?? "No OCR yet")
                LabeledContent("New observations", value: d.recorded.formatted())
                LabeledContent("Counters since", value: d.since.formatted())
            }
            Section("System power") {
                LabeledContent("Battery charge", value: d.batteryPercent.map { "\($0)%" } ?? "Unavailable")
                LabeledContent("Low Power Mode", value: d.lowPower ? "On" : "Off")
                Text("Battery charge is for the whole Mac, not an estimate for Clancy. CPU is one-core equivalent and excludes WindowServer and other processes. Compare Clancy on and paused in Activity Monitor for a system-wide view.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Settings") {
                Stepper(value: focusDelay, in: SamplingPolicy.Timing.focusDelayRange, step: 0.5) {
                    LabeledContent("Wait after switching windows",
                                   value: "\(collector.captureTiming.focusDelay.formatted()) s")
                }
                Stepper(value: captureInterval, in: SamplingPolicy.Timing.intervalRange) {
                    LabeledContent("Screenshot interval",
                                   value: "\(collector.captureTiming.interval.formatted()) s")
                }
                Text("The wait applies before the first screenshot. The interval limits all screenshots, even while scrolling.")
                    .font(.caption).foregroundStyle(.secondary)
                Toggle("Save Window Images", isOn: Binding(get: { collector.saveImages }, set: collector.setSaveImages))
                Text("Images may contain sensitive information. Turning this off does not remove existing images.")
                    .font(.caption).foregroundStyle(.secondary)
                Button(collector.loginEnabled ? "Disable Launch at Login" : "Enable Launch at Login", action: collector.toggleLogin)
                if collector.archiveError != nil { Button("Retry Opening Archive", action: collector.openArchive) }
                Button("Show Database in Finder", action: collector.revealArchive).disabled(collector.archive == nil)
            }
            if let error = collector.archiveError ?? collector.settingsError {
                Section("Error") { Text(error).foregroundStyle(.red).textSelection(.enabled) }
            }
        }
        .formStyle(.grouped)
    }
}

private struct ExclusionsView: View {
    @ObservedObject var collector: Collector
    @State private var selection: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Built-in exclusions always apply. Pause collection or exclude the browser before displaying secrets inside it, including passwords from an extension.")
            List(collector.exclusions.union(WindowSampler.protectedBundleIDs).sorted(), id: \.self, selection: $selection) { identifier in
                if WindowSampler.protectedBundleIDs.contains(identifier) {
                    LabeledContent(identifier, value: "Always excluded").tag(identifier)
                } else {
                    Text(identifier).tag(identifier)
                }
            }
            HStack {
                Button("Exclude App...", action: collector.addExclusion)
                Button("Remove Exclusion") {
                    if let selection { collector.removeExclusion(selection) }
                    selection = nil
                }.disabled(selection.map { WindowSampler.protectedBundleIDs.contains($0) } ?? true)
            }
        }
        .padding()
    }
}

private func displayCPU(_ percent: Double?) -> String {
    percent.map { $0.formatted(.number.precision(.fractionLength(1))) + "%" } ?? "--"
}

private func displayBytes(_ bytes: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
}
