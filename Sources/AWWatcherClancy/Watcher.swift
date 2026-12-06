import Darwin
import Foundation

struct WatcherError: Error {
    let message: String
    init(_ message: String) { self.message = message }
}

private struct Options {
    static let usage = "Usage: aw-watcher-clancy [--once] [--archive PATH] [--state PATH] [--port PORT] [--hostname NAME]"
    private static let support = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
        .appendingPathComponent("Library/Application Support", isDirectory: true)
    private static let privateDirectory = support.appendingPathComponent("aw-watcher-clancy", isDirectory: true)

    var once = false
    var archive = Options.support.appendingPathComponent("Clancy/history.sqlite3")
    var state = Options.privateDirectory.appendingPathComponent("cursor.json")
    var port = 5600
    var hostname: String?
    let keyFile = Options.privateDirectory.appendingPathComponent("api-key")

    init?(_ arguments: ArraySlice<String>) throws {
        var options = arguments.makeIterator()
        while let option = options.next() {
            func argument() throws -> String {
                guard let value = options.next(), !value.isEmpty, !value.hasPrefix("--") else {
                    throw WatcherError("Missing value for \(option).")
                }
                return value
            }
            switch option {
            case "--help", "-h": return nil
            case "--once": once = true
            case "--archive": archive = Self.fileURL(try argument())
            case "--state": state = Self.fileURL(try argument())
            case "--port":
                guard let number = Int(try argument()), (1...65_535).contains(number) else {
                    throw WatcherError("--port must be between 1 and 65535.")
                }
                port = number
            case "--hostname":
                let name = try argument()
                guard ActivityWatch.validHostname(name) else { throw WatcherError("Invalid --hostname value.") }
                hostname = name
            default: throw WatcherError("Unrecognized command-line option.")
            }
        }
    }

    private static func fileURL(_ path: String) -> URL {
        URL(fileURLWithPath: (path as NSString).expandingTildeInPath, isDirectory: false)
    }
}

@main
struct Watcher {
    static func main() async {
        let options: Options
        do {
            guard let parsed = try Options(CommandLine.arguments.dropFirst()) else {
                print(Options.usage)
                return
            }
            options = parsed
        } catch {
            report(message(for: error))
            report(Options.usage)
            exit(2)
        }

        umask(0o077)
        do {
            let state = try State(url: options.state)
            let server = ActivityWatch(port: options.port, key: try activityWatchKey(at: options.keyFile))
            var previousError: String?
            while true {
                do {
                    try await sync(options: options, server: server, state: state)
                    previousError = nil
                } catch {
                    if options.once { throw error }
                    let problem = message(for: error)
                    if problem != previousError { report(problem) }
                    previousError = problem
                }
                if options.once { return }
                try await Task.sleep(for: .seconds(5))
            }
        } catch {
            report(message(for: error))
            exit(1)
        }
    }

    private static func sync(options: Options, server: ActivityWatch, state: State) async throws {
        let archive = try Archive(path: options.archive.path)
        // Capture a high-water mark so --once has a defined stopping point even while Clancy runs.
        let end = try archive.lastReadingID()
        let destination = try await server.destination(hostname: options.hostname)
        var position = state.position(archiveID: archive.id, destination: destination)
        // Rust can acknowledge writes before committing. The highest server-assigned ID
        // is our newest receipt, so its loss can mean a crash rolled back recent inserts.
        if let receipt = position.receipt,
           try await server.stillHas(receipt, archiveID: archive.id, destination: destination) == false {
            position = .empty
        }
        while position.readingID < end {
            let readings = try archive.readings(after: position.readingID, through: end)
            guard let last = readings.last else { return }
            let receipt = try await server.synchronize(
                readings, archiveID: archive.id, destination: destination, previousReceipt: position.receipt
            )
            position = Position(readingID: last.id, receipt: receipt)
            try state.save(position, archiveID: archive.id, destination: destination)
        }
    }

    private static func message(for error: Error) -> String {
        (error as? WatcherError)?.message ?? "The watcher could not synchronize."
    }

    private static func report(_ message: String) {
        FileHandle.standardError.write(Data("aw-watcher-clancy: \(message)\n".utf8))
    }
}
