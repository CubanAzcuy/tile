#if canImport(Darwin)
import Darwin
import Foundation
import XCTest
@testable import TileCore

/// A server on 127.0.0.1 that answers with the login it was sent, and sends "/away" on to another name of itself, "/here" to the same.
private final class RedirectServer: @unchecked Sendable {
    let port: UInt16
    private let fd: Int32

    init() throws {
        let s = socket(AF_INET, SOCK_STREAM, 0)
        var a = sockaddr_in()
        a.sin_family = sa_family_t(AF_INET)
        a.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let ok = withUnsafeMutablePointer(to: &a) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(s, $0, length) == 0 && listen(s, 8) == 0 && getsockname(s, $0, &length) == 0 }
        }
        guard ok else { throw NSError(domain: "RedirectServer", code: Int(errno)) }
        (port, fd) = (UInt16(bigEndian: a.sin_port), s)
        DispatchQueue(label: "accept").async { [port] in
            while true {
                let c = accept(s, nil, nil)
                if c < 0 { break }
                Self.answer(c, port)
                close(c)
            }
        }
    }
    func stop() { shutdown(fd, 2); close(fd) }

    private static func answer(_ c: Int32, _ port: UInt16) {
        var data: [UInt8] = [], buffer = [UInt8](repeating: 0, count: 4096)
        while !String(decoding: data, as: UTF8.self).contains("\r\n\r\n") {
            let n = recv(c, &buffer, buffer.count, 0)
            if n <= 0 { return }
            data += buffer[..<n]
        }
        let lines = String(decoding: data, as: UTF8.self).components(separatedBy: "\r\n")
        let path = lines[0].components(separatedBy: " ")[1]
        var out = "HTTP/1.1 302 Found\r\nConnection: close\r\nContent-Length: 0\r\nLocation: "
        if path == "/away" { out += "http://localhost:\(port)/end\r\n\r\n" }
        else if path == "/here" { out += "/end\r\n\r\n" }
        else {
            let sent = lines.dropFirst().map { $0.lowercased() }.filter { $0.hasPrefix("x-emby-token") || $0.hasPrefix("authorization") || $0.hasPrefix("accept:") }
            let body = sent.sorted().joined(separator: ", ")
            out = "HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Length: \(body.utf8.count)\r\n\r\n" + body
        }
        _ = out.withCString { send(c, $0, strlen($0), 0) }
    }
}

final class RedirectTests: XCTestCase {
    func testALoginStaysWithItsServer() async throws {
        let server = try RedirectServer()
        defer { server.stop() }
        let headers = ["X-Emby-Token": "secret", "Authorization": "secret", "Accept": "image/*"]
        func sent(_ path: String, _ client: PlatformNetworkClient = PlatformNetworkClient()) async throws -> String {
            let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)\(path)"))
            return String(decoding: try await client.execute(NetworkRequest(url: url, headers: headers)).body, as: UTF8.self)
        }
        let away = try await sent("/away"), here = try await sent("/here"), direct = try await sent("/end")
        XCTAssertEqual(away, "accept: image/*")
        let ownSession = try await sent("/away", PlatformNetworkClient(session: URLSession(configuration: .ephemeral)))
        XCTAssertEqual(ownSession, "accept: image/*", "a session of the app's own")
        XCTAssertEqual(direct, "accept: image/*, authorization: secret, x-emby-token: secret")
        XCTAssertTrue(here.contains("x-emby-token: secret"), here)
    }

    func testWhatIsAnotherServer() throws {
        for (old, new, leaves) in [("http://nas.lan/a", "https://nas.lan/a", false), ("https://nas.lan/a", "http://nas.lan/a", true),
                                   ("http://nas.lan:8096/a", "http://nas.lan:8097/a", true), ("https://nas.lan/a", "https://NAS.lan:443/b", false),
                                   ("https://nas.lan/a", "https://cdn.lan/a", true)] {
            XCTAssertEqual(RedirectHeaders.leavesServer(from: try XCTUnwrap(URL(string: old)), to: try XCTUnwrap(URL(string: new))), leaves, "\(old) \(new)")
        }
    }
}
#endif
