import Foundation

/// A mailbox on the internet for Macs that aren't on the same network: boxes with hashed names holding
/// bytes the Macs sealed themselves.
protocol RelayBoxes: AnyObject, Sendable {
    /// nil: no such box (or it expired). `.unchanged` when `etag` still matches.
    func get(_ id: String, etag: String?) async throws -> RelayItem?
    func put(_ id: String, _ data: Data, ttl: Int) async throws
    func delete(_ id: String) async throws
}

enum RelayItem {
    case data(Data, etag: String?)
    case unchanged
}

enum RelayError: Error { case status(Int) }

/// Decibel's relay (relay/worker.js), a Cloudflare Worker.
final class HTTPRelay: RelayBoxes {
    let base: URL
    private let session: URLSession

    init(base: URL) {
        self.base = base
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        session = URLSession(configuration: config)
    }

    private func request(_ id: String, _ method: String, ttl: Int? = nil) -> URLRequest {
        var components = URLComponents(url: base.appendingPathComponent("v1/box/\(id)"), resolvingAgainstBaseURL: false)!
        if let ttl { components.queryItems = [URLQueryItem(name: "ttl", value: String(ttl))] }
        var request = URLRequest(url: components.url!)
        request.httpMethod = method
        return request
    }

    func get(_ id: String, etag: String?) async throws -> RelayItem? {
        var request = request(id, "GET")
        if let etag { request.setValue(etag, forHTTPHeaderField: "If-None-Match") }
        let (data, response) = try await session.data(for: request)
        let http = response as? HTTPURLResponse
        switch http?.statusCode ?? 0 {
        case 200: return .data(data, etag: http?.value(forHTTPHeaderField: "ETag"))
        case 304: return .unchanged
        case 404: return nil
        case let code: throw RelayError.status(code)
        }
    }

    func put(_ id: String, _ data: Data, ttl: Int) async throws {
        var request = request(id, "PUT", ttl: ttl)
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        let (_, response) = try await session.upload(for: request, from: data)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(code) else { throw RelayError.status(code) }
    }

    func delete(_ id: String) async throws {
        _ = try await session.data(for: request(id, "DELETE"))
    }
}

/// The same, in memory: for the self-test.
final class MemoryRelay: RelayBoxes, @unchecked Sendable {
    private var boxes: [String: (Data, Int)] = [:]
    private var counter = 0
    private let lock = NSLock()

    func get(_ id: String, etag: String?) async throws -> RelayItem? {
        lock.withLock {
            guard let (data, at) = boxes[id] else { return nil }
            return etag == "\(at)" ? .unchanged : .data(data, etag: "\(at)")
        }
    }

    func put(_ id: String, _ data: Data, ttl: Int) async throws {
        lock.withLock { counter += 1; boxes[id] = (data, counter) }
    }

    func delete(_ id: String) async throws {
        _ = lock.withLock { boxes.removeValue(forKey: id) }
    }
}
