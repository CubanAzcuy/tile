#if TILE_NO_FOUNDATION && (os(Android) || os(Linux))
import SwiftMultiplatformFoundation
#else
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#endif

/// Which of a request's headers follow a redirect to another server. A login can have any name (`X-Emby-Token`), so only those
/// known to hold none do.
enum RedirectHeaders {
    private static let harmless: Set<String> = ["accept", "accept-language", "accept-encoding", "user-agent", "referer", "cache-control",
                                                "if-none-match", "if-modified-since", "range", "if-range"]
    static func privateNames(_ names: some Sequence<String>) -> [String] { names.filter { !harmless.contains($0.lowercased()) } }
}

#if !TILE_NO_FOUNDATION || !(os(Android) || os(Linux))
extension RedirectHeaders {
    /// The same server moving from http to https, both at their usual ports, is not another one.
    static func leavesServer(from old: URL, to new: URL) -> Bool {
        let a = place(old), b = place(new)
        return a != b && !(a.host == b.host && a.scheme == "http" && a.port == 80 && b.scheme == "https" && b.port == 443)
    }
    private static func place(_ url: URL) -> (scheme: String, host: String, port: Int) {
        let scheme = url.scheme?.lowercased() ?? ""
        return (scheme, url.host?.lowercased() ?? "", url.port ?? (scheme == "https" ? 443 : 80))
    }
}

/// Takes the private headers off a redirect to another server.
final class RedirectGuard: NSObject, URLSessionTaskDelegate {
    private let original: URL
    private let names: [String]
    init(_ request: NetworkRequest) { original = request.url; names = RedirectHeaders.privateNames(request.headers.keys) }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        var next = request
        if let url = next.url, RedirectHeaders.leavesServer(from: original, to: url) {
            for name in names { next.setValue(nil, forHTTPHeaderField: name) }
        }
        completionHandler(next)
    }
}
#endif
