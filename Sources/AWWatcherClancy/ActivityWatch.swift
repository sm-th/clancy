import Foundation

final class ActivityWatch {
    private static let client = "aw-watcher-clancy"
    private static let type = "app.clancy.ocr"
    private let port: Int
    private let key: String?
    private let session: URLSession
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    private let dateFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter
    }()

    init(port: Int, key: String?) {
        self.port = port
        self.key = key
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [
            "HTTPEnable": 0, "HTTPSEnable": 0, "SOCKSEnable": 0,
            "ProxyAutoConfigEnable": 0, "ProxyAutoDiscoveryEnable": 0,
            "ExceptionsList": ["127.0.0.1"],
        ]
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 30
        session = URLSession(configuration: config, delegate: RefuseRedirects(), delegateQueue: nil)
    }

    deinit { session.invalidateAndCancel() }

    func destination(hostname preferredHostname: String?) async throws -> Destination {
        let (body, _) = try await request("GET", "info", operation: "read server info")
        let info = try decode(ServerInfo.self, body, operation: "read server info")
        guard let host = preferredHostname ?? info.hostname, Self.validHostname(host) else {
            throw WatcherError("ActivityWatch has no usable hostname. Supply --hostname NAME.")
        }
        let bucket = "\(Self.client)_\(host)"
        let path = "buckets/\(bucket)"
        var (metadata, status) = try await request("GET", path, operation: "read bucket", allowing: [404])
        if status == 404 {
            let creation = BucketMetadata(id: bucket, type: Self.type, client: Self.client, hostname: host, created: nil)
            _ = try await request("POST", path, operation: "create bucket", body: encode(creation), allowing: [304, 409])
            (metadata, _) = try await request("GET", path, operation: "read bucket")
        }
        let stored = try decode(BucketMetadata.self, metadata, operation: "read bucket")
        guard stored.id == bucket, stored.type == Self.type, stored.client == Self.client, stored.hostname == host else {
            throw WatcherError("The ActivityWatch bucket already exists with incompatible metadata.")
        }
        return Destination(port: port, bucket: bucket, deviceID: info.device_id, bucketCreated: stored.created)
    }

    static func validHostname(_ name: String) -> Bool {
        !name.isEmpty && name != "!local" && !name.contains("/") && !name.contains("\\") &&
            !name.unicodeScalars.contains { CharacterSet.whitespacesAndNewlines.contains($0) || CharacterSet.controlCharacters.contains($0) }
    }

    func stillHas(_ receipt: Receipt, archiveID: String, destination: Destination) async throws -> Bool {
        let path = "buckets/\(destination.bucket)/events/\(receipt.serverID)"
        let (body, status) = try await request("GET", path, operation: "check last event receipt", allowing: [404])
        guard status != 404 else { return false }
        let event = try decode(SourceEvent?.self, body, operation: "check last event receipt")
        return event?.data?.source_id == "\(archiveID):\(receipt.readingID)"
    }

    func synchronize(_ readings: [Reading], archiveID: String, destination: Destination, previousReceipt: Receipt?) async throws -> Receipt? {
        let path = "buckets/\(destination.bucket)/events"
        var receipt = previousReceipt
        func track(_ readingID: Int64, _ serverID: Int64) {
            if serverID > (receipt?.serverID ?? 0) {
                receipt = Receipt(readingID: readingID, serverID: serverID)
            }
        }
        func send(_ batch: PostBatch, window: [URLQueryItem]) async throws {
            let stored = try await submit(batch, at: path, window: window)
            for (sourceID, readingID) in batch.readings {
                if let serverID = stored[sourceID] { track(readingID, serverID) }
            }
        }
        // ID order, unlike wall-clock order, survives clock changes. Group by actual timestamp
        // so backfill/recovery never fetches a large historical time span in one request.
        for (bin, group) in Dictionary(grouping: readings, by: { floor($0.firstSeen / 300) }) {
            let window = try timeWindow(start: bin * 300, end: (bin + 1) * 300)
            let existing = try await storedEvents(at: path, window: window)
            var batch = PostBatch()
            for reading in group {
                let sourceID = "\(archiveID):\(reading.id)"
                if let serverID = existing[sourceID] {
                    track(reading.id, serverID)
                    continue
                }
                let confirmed = reading.lastSeen - reading.firstSeen
                let capturedAt = try timestamp(reading.firstSeen)
                let event = Event(timestamp: capturedAt, duration: confirmed == 0 ? 1 : confirmed, data: Event.Fields(
                    source_id: sourceID, app: reading.app, bundle_id: reading.bundleID, text: reading.text,
                    captured_at: capturedAt, last_confirmed_at: try timestamp(reading.lastSeen),
                    confirmed_seconds: confirmed, single_capture: confirmed == 0
                ))
                let encoded = try encode(event)
                // Stay below the usual Rust JSON request limit without splitting a reading.
                if !batch.readings.isEmpty && batch.body.count + encoded.count + 2 > 512 * 1_024 {
                    batch.body.append(93) // ']'
                    try await send(batch, window: window)
                    batch = PostBatch()
                }
                batch.append(encoded, sourceID: sourceID, readingID: reading.id)
            }
            if !batch.readings.isEmpty {
                batch.body.append(93) // ']'
                try await send(batch, window: window)
            }
        }
        return receipt
    }

    private func submit(_ batch: PostBatch, at path: String, window: [URLQueryItem]) async throws -> [String: Int64] {
        let (body, _) = try await request("POST", path, operation: "post events", body: batch.body)
        let echoed: [SourceEvent]
        if let events = try? decoder.decode([SourceEvent].self, from: body) {
            echoed = events
        } else if let event = try decode(SourceEvent?.self, body, operation: "post events") {
            echoed = [event]
        } else {
            echoed = []
        }
        let acknowledged = eventIDs(echoed)
        if batch.readings.keys.allSatisfy({ acknowledged[$0] != nil }) { return acknowledged }
        // Python can return null or [] after a successful bulk insert. Look for every source ID
        // before checkpointing; if any is absent, the next attempt reconciles the batch again.
        let stored = try await storedEvents(at: path, window: window)
        guard batch.readings.keys.allSatisfy({ stored[$0] != nil }) else {
            throw WatcherError("ActivityWatch did not confirm all posted events. The watcher will reconcile before reposting.")
        }
        return stored
    }

    private func storedEvents(at path: String, window: [URLQueryItem]) async throws -> [String: Int64] {
        let (body, _) = try await request("GET", path, operation: "reconcile events", query: window)
        return eventIDs(try decode([SourceEvent].self, body, operation: "reconcile events"))
    }

    private func eventIDs(_ events: [SourceEvent]) -> [String: Int64] {
        var ids: [String: Int64] = [:]
        for event in events {
            if let sourceID = event.data?.source_id { ids[sourceID] = max(ids[sourceID] ?? 0, event.id ?? 0) }
        }
        return ids
    }

    private func timeWindow(start: Double, end: Double) throws -> [URLQueryItem] {
        [
            URLQueryItem(name: "start", value: try timestamp(start - 1)),
            URLQueryItem(name: "end", value: try timestamp(end + 1)),
        ]
    }

    private func request(_ method: String, _ path: String, operation: String, body: Data? = nil,
                         query: [URLQueryItem] = [], allowing: [Int] = []) async throws -> (Data, Int) {
        var components = URLComponents()
        components.scheme = "http"
        components.host = "127.0.0.1"
        components.port = port
        components.path = "/api/0/\(path)"
        if !query.isEmpty { components.queryItems = query }
        guard let url = components.url else { throw WatcherError("Could not form a loopback ActivityWatch request.") }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.httpMethod = method
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if body != nil { request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        if let key { request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
        let received: (Data, URLResponse)
        do {
            received = try await session.data(for: request)
        } catch {
            throw WatcherError("Could not \(operation) on loopback ActivityWatch (network error \((error as NSError).code)).")
        }
        guard let status = (received.1 as? HTTPURLResponse)?.statusCode else {
            throw WatcherError("ActivityWatch returned a non-HTTP response while trying to \(operation).")
        }
        guard (200..<300).contains(status) || allowing.contains(status) else {
            let hint = status == 401 ? " Check the ActivityWatch API key." : ""
            throw WatcherError("Could not \(operation) on ActivityWatch (HTTP \(status)).\(hint)")
        }
        return (received.0, status)
    }

    private func timestamp(_ seconds: Double) throws -> String {
        // Rust ActivityWatch stores signed 64-bit nanoseconds since the epoch.
        guard abs(seconds) < 9_223_372_036 else { throw WatcherError("A reading timestamp is outside ActivityWatch's supported range.") }
        let whole = floor(seconds)
        let micros = Int32(((seconds - whole) * 1_000_000).rounded())
        let date = Date(timeIntervalSince1970: whole + (micros == 1_000_000 ? 1 : 0))
        let integral = dateFormatter.string(from: date)
        return String(integral.dropLast()) + String(format: ".%06dZ", micros % 1_000_000)
    }

    private func encode<T: Encodable>(_ value: T) throws -> Data {
        do { return try encoder.encode(value) }
        catch { throw WatcherError("Could not encode an ActivityWatch request.") }
    }

    private func decode<T: Decodable>(_ type: T.Type, _ data: Data, operation: String) throws -> T {
        do { return try decoder.decode(type, from: data) }
        catch { throw WatcherError("ActivityWatch returned invalid JSON while trying to \(operation).") }
    }
}

private final class RefuseRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

private struct PostBatch {
    var body = Data([91]) // '['
    var readings: [String: Int64] = [:]

    mutating func append(_ event: Data, sourceID: String, readingID: Int64) {
        if !readings.isEmpty { body.append(44) } // ','
        body.append(event)
        readings[sourceID] = readingID
    }
}

private struct ServerInfo: Decodable {
    let hostname: String?
    let device_id: String?
}

private struct BucketMetadata: Codable {
    let id: String
    let type: String
    let client: String
    let hostname: String
    let created: String?
}

private struct Event: Encodable {
    struct Fields: Encodable {
        let source_id: String
        let app: String
        let bundle_id: String
        let text: String
        let captured_at: String
        let last_confirmed_at: String
        let confirmed_seconds: Double
        let single_capture: Bool
    }

    let timestamp: String
    let duration: Double
    let data: Fields
}

private struct SourceEvent: Decodable {
    struct Fields: Decodable {
        let source_id: String?
    }

    let id: Int64?
    let data: Fields?
}
