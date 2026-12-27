#if TILE_NO_FOUNDATION && (os(Android) || os(Linux))
import SwiftMultiplatformFoundation
#else
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#endif

/// An immutable description of a single HTTP request.
public struct NetworkRequest: Sendable, Hashable {
    public var url: URL
    public var method: String
    public var headers: [String: String]

    public init(url: URL, method: String = "GET", headers: [String: String] = [:]) {
        self.url = url
        self.method = method
        self.headers = headers
    }
}

/// The outcome of a completed HTTP exchange.
public struct NetworkResponse: Sendable {
    public let statusCode: Int
    public let headers: [String: String]
    public let body: Data
    public let receivedAt: Date

    public init(statusCode: Int, headers: [String: String], body: Data, receivedAt: Date = Date()) {
        self.statusCode = statusCode
        self.headers = headers
        self.body = body
        self.receivedAt = receivedAt
    }

    /// Case-insensitive header lookup.
    public func header(_ name: String) -> String? {
        for (key, value) in headers where key.lowercased() == name.lowercased() {
            return value
        }
        return nil
    }
}

/// Transport abstraction so custom HTTP stacks (NIO, Android, ...) drop in
/// cleanly without touching the fetcher.
public protocol NetworkClient: Sendable {
    func execute(_ request: NetworkRequest) async throws -> NetworkResponse
}

/// A client that can write a successful body straight into a file, so a large picture isn't held in memory.
public protocol StreamingNetworkClient: NetworkClient {
    /// The file appears only when all of the body came; then the response's `body` is empty.
    /// An unsuccessful status writes nothing and comes back with its body.
    func download(_ request: NetworkRequest, to file: URL) async throws -> NetworkResponse
}

#if !TILE_NO_FOUNDATION || !(os(Android) || os(Linux))
/// `URLSession`-backed `NetworkClient` (Apple platforms, Linux, Windows via
/// `FoundationNetworking`).
public final class URLSessionNetworkClient: NetworkClient, @unchecked Sendable {
    private let session: URLSession

    public init(session: URLSession = URLSessionNetworkClient.defaultSession()) {
        #if canImport(FoundationNetworking)
        // A redirect is only shown to the session's own delegate there, not to one given with the request.
        self.session = session.delegate == nil ? URLSession(configuration: session.configuration, delegate: RedirectGuard(), delegateQueue: nil) : session
        #else
        self.session = session
        #endif
    }

    /// Without URLSession's own cache (Tile keeps what it needs), and giving up on a silent server after 10 s, as Android does.
    public static func defaultSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 10
        return URLSession(configuration: configuration, delegate: RedirectGuard(), delegateQueue: nil)
    }

    public func execute(_ request: NetworkRequest) async throws -> NetworkResponse {
        var urlRequest = URLRequest(url: request.url, timeoutInterval: session.configuration.timeoutIntervalForRequest)
        urlRequest.httpMethod = request.method
        for (name, value) in request.headers {
            urlRequest.setValue(value, forHTTPHeaderField: name)
        }
        // A session with a delegate of its own keeps its own rule for redirects.
        let (data, urlResponse) = try await session.data(for: urlRequest, delegate: session.delegate == nil ? RedirectGuard() : nil)
        let statusCode = (urlResponse as? HTTPURLResponse)?.statusCode ?? 200
        var headers: [String: String] = [:]
        if let http = urlResponse as? HTTPURLResponse {
            for (name, value) in http.allHeaderFields {
                if let key = name as? String, let stringValue = value as? String {
                    headers[key] = stringValue
                }
            }
        }
        return NetworkResponse(
            statusCode: statusCode,
            headers: headers,
            body: data,
            receivedAt: Date()
        )
    }
}

/// The client used when none is given.
public typealias PlatformNetworkClient = URLSessionNetworkClient
#endif
