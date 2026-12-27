#if TILE_NO_FOUNDATION && (os(Android) || os(Linux))
import SwiftMultiplatformFoundation
import SwiftMultiplatformHttp

/// `NetworkClient` over SwiftMultiplatformHttp: HttpURLConnection on Android, libcurl on Linux.
public final class SwiftMultiplatformHttpNetworkClient: StreamingNetworkClient {
    private let http: any HttpClient

    public init(http: any HttpClient = PlatformHttp()) { self.http = http }

    public func execute(_ request: NetworkRequest) async throws -> NetworkResponse {
        response(try await http.send(wire(request)))
    }

    public func download(_ request: NetworkRequest, to file: URL) async throws -> NetworkResponse {
        do {
            return response(try await http.download(wire(request), to: file.path))
        } catch HttpError.invalidRequest {
            // The file can't be written (no room, or the folder is gone): the picture still shows, from memory.
            return try await execute(request)
        }
    }

    private func wire(_ request: NetworkRequest) -> HttpRequest {
        var out = HttpRequest(request.url.absoluteString, method: request.method)
        for (name, value) in request.headers { out.headers.add(name, value) }
        out.privateHeaders = RedirectHeaders.privateNames(request.headers.keys)
        // Some servers refuse a request without one.
        if out.headers["User-Agent"] == nil { out.headers["User-Agent"] = "Tile/1.0" }
        return out
    }

    private func response(_ r: HttpResponse) -> NetworkResponse {
        // Repeated names joined with ", ", as URLSession gives them.
        var headers: [String: String] = [:]
        var names: [String: String] = [:]
        for (name, value) in r.headers.fields {
            let key = names[name.lowercased()] ?? name
            names[name.lowercased()] = key
            headers[key] = headers[key].map { $0 + ", " + value } ?? value
        }
        return NetworkResponse(statusCode: r.status, headers: headers, body: Data(r.body))
    }
}

/// The client used when none is given.
public typealias PlatformNetworkClient = SwiftMultiplatformHttpNetworkClient
#endif
