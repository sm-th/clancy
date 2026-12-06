import Darwin
import Foundation

struct Destination: Codable, Equatable {
    let port: Int
    let bucket: String
    let deviceID: String?
    let bucketCreated: String?
}

struct Receipt: Codable {
    let readingID: Int64
    let serverID: Int64
}

struct Position: Codable {
    let readingID: Int64
    let receipt: Receipt?

    static let empty = Position(readingID: 0, receipt: nil)
}

final class State {
    private struct Checkpoint: Codable {
        let archiveID: String
        let destination: Destination
        let position: Position
    }

    private struct FileContents: Codable {
        let version: Int
        var checkpoints: [Checkpoint]
    }

    private let url: URL
    private let lock: Int32
    private var contents: FileContents

    init(url: URL) throws {
        let path = url.standardizedFileURL.resolvingSymlinksInPath()
        do {
            try FileManager.default.createDirectory(
                at: path.deletingLastPathComponent(), withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        } catch {
            throw WatcherError("Could not create the watcher state directory.")
        }

        // Lock a separate inode: replacing the checkpoint atomically must not release the lock.
        let fd = open(path.path + ".lock", O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw WatcherError("Could not open the watcher state lock (errno \(errno)).") }
        do {
            guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
                if errno == EWOULDBLOCK { throw WatcherError("Another watcher is using this state file.") }
                throw WatcherError("Could not lock watcher state (errno \(errno)).")
            }
            contents = try Self.load(path)
        } catch {
            close(fd)
            throw error
        }
        self.url = path
        lock = fd
    }

    deinit { close(lock) }

    func position(archiveID: String, destination: Destination) -> Position {
        contents.checkpoints.first { $0.archiveID == archiveID && $0.destination == destination }?.position ?? .empty
    }

    func save(_ position: Position, archiveID: String, destination: Destination) throws {
        var next = contents
        let checkpoint = Checkpoint(archiveID: archiveID, destination: destination, position: position)
        if let index = next.checkpoints.firstIndex(where: { $0.archiveID == archiveID && $0.destination == destination }) {
            next.checkpoints[index] = checkpoint
        } else {
            next.checkpoints.append(checkpoint)
        }
        do {
            try JSONEncoder().encode(next).write(to: url, options: .atomic)
        } catch {
            throw WatcherError("Could not save the watcher checkpoint.")
        }
        contents = next
    }

    private static func load(_ url: URL) throws -> FileContents {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return FileContents(version: 1, checkpoints: [])
        } catch {
            throw WatcherError("Could not read the watcher state file.")
        }
        guard let contents = try? JSONDecoder().decode(FileContents.self, from: data), contents.version == 1,
              contents.checkpoints.allSatisfy({ $0.position.readingID > 0 }) else {
            throw WatcherError("Invalid watcher state file. Move it aside to reconcile against ActivityWatch.")
        }
        return contents
    }
}

func activityWatchKey(at url: URL) throws -> String? {
    let key: String
    if let environment = ProcessInfo.processInfo.environment["AW_API_KEY"] {
        key = environment
    } else {
        let fd = open(url.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
        if fd < 0, errno == ENOENT { return nil }
        guard fd >= 0 else { throw WatcherError("Could not open the ActivityWatch API key file.") }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG),
              info.st_uid == geteuid(), info.st_mode & 0o077 == 0,
              let data = try? (file.read(upToCount: 8_193) ?? Data()), data.count <= 8_192,
              let line = String(data: data, encoding: .utf8) else {
            throw WatcherError("The ActivityWatch API key file must be a small, owner-only regular file (chmod 600).")
        }
        if line.hasSuffix("\r\n") || line.hasSuffix("\n") { key = String(line.dropLast()) }
        else { key = line }
    }
    if key.isEmpty { return nil }
    guard key.utf8.allSatisfy({ $0 >= 33 && $0 <= 126 }) else {
        throw WatcherError("The ActivityWatch API key must be one non-whitespace ASCII token.")
    }
    return key
}
