import Foundation
import Network

struct HTTPRequest {
    let method: String
    let path: String
    let headers: [String: String]   // nomes em minúsculas
    let body: Data

    /// Devolve a requisição quando o buffer já tem cabeçalho e corpo completos.
    static func parse(_ buffer: Data) -> HTTPRequest? {
        guard let sep = buffer.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        guard let head = String(data: buffer[buffer.startIndex..<sep.lowerBound], encoding: .utf8) else { return nil }
        var lines = head.components(separatedBy: "\r\n")
        let requestLine = lines.removeFirst().split(separator: " ")
        guard requestLine.count >= 2 else { return nil }
        var headers: [String: String] = [:]
        for line in lines {
            guard let idx = line.firstIndex(of: ":") else { continue }
            let name = line[..<idx].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: idx)...].trimmingCharacters(in: .whitespaces)
            headers[name] = value
        }
        let length = Int(headers["content-length"] ?? "0") ?? 0
        let bodyStart = sep.upperBound
        guard buffer.count - (bodyStart - buffer.startIndex) >= length else { return nil }
        let body = buffer[bodyStart..<(bodyStart + length)]
        return HTTPRequest(method: String(requestLine[0]), path: String(requestLine[1]), headers: headers, body: Data(body))
    }
}

struct HTTPResponse {
    var status: Int
    var headers: [String: String] = [:]
    var body: Data = Data()

    static func json(_ obj: Any, status: Int = 200) -> HTTPResponse {
        let data = (try? JSONSerialization.data(withJSONObject: obj)) ?? Data("{}".utf8)
        return HTTPResponse(status: status, headers: ["Content-Type": "application/json"], body: data)
    }

    static func text(_ status: Int, _ text: String) -> HTTPResponse {
        HTTPResponse(status: status, headers: ["Content-Type": "text/plain; charset=utf-8"], body: Data(text.utf8))
    }

    func serialize() -> Data {
        let reasons = [200: "OK", 202: "Accepted", 400: "Bad Request", 401: "Unauthorized", 403: "Forbidden",
                       404: "Not Found", 405: "Method Not Allowed", 413: "Payload Too Large", 500: "Internal Server Error"]
        var head = "HTTP/1.1 \(status) \(reasons[status] ?? "Status")\r\n"
        for (k, v) in headers { head += "\(k): \(v)\r\n" }
        head += "Content-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        var out = Data(head.utf8)
        out.append(body)
        return out
    }
}

/// Servidor HTTP mínimo, só em 127.0.0.1.
final class HTTPServer {
    typealias Handler = (HTTPRequest) async -> HTTPResponse

    private let port: UInt16
    private let handler: Handler
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "mac-computer-use.http", attributes: .concurrent)
    private static let maxBody = 4 * 1024 * 1024

    init(port: UInt16, handler: @escaping Handler) {
        self.port = port
        self.handler = handler
    }

    func start() throws {
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!)
        let listener = try NWListener(using: params)
        listener.newConnectionHandler = { [weak self] conn in self?.accept(conn) }
        listener.stateUpdateHandler = { state in
            if case .failed(let error) = state { NSLog("MacComputerUse: listener falhou: \(error)") }
        }
        listener.start(queue: queue)
        self.listener = listener
    }

    private final class Connection {
        let conn: NWConnection
        var buffer = Data()
        init(_ conn: NWConnection) { self.conn = conn }
    }

    private func accept(_ nw: NWConnection) {
        let c = Connection(nw)
        nw.start(queue: queue)
        receive(c)
    }

    private func receive(_ c: Connection) {
        c.conn.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data { c.buffer.append(data) }
            if c.buffer.count > HTTPServer.maxBody {
                self.send(.text(413, "payload too large"), on: c)
                return
            }
            if let req = HTTPRequest.parse(c.buffer) {
                let handler = self.handler
                Task {
                    let resp = await handler(req)
                    self.send(resp, on: c)
                }
                return
            }
            if isComplete || error != nil { c.conn.cancel(); return }
            self.receive(c)
        }
    }

    private func send(_ resp: HTTPResponse, on c: Connection) {
        c.conn.send(content: resp.serialize(), completion: .contentProcessed { _ in c.conn.cancel() })
    }
}
