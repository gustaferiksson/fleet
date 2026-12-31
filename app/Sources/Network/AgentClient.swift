import Foundation

struct AgentError: LocalizedError {
    let status: Int
    let message: String

    var errorDescription: String? {
        let summary = switch status {
        case 403: "This device is not allowed to do that."
        case 404: "The server does not know this service."
        case 409: "The server refused the request."
        case 422: "The Mac did not accept the password."
        default: "The server answered HTTP \(status)."
        }
        return message.isEmpty || status == 422 ? summary : "\(summary) (\(message))"
    }
}

struct AgentClient {
    let address: String
    let spkiId: String

    func status(signedBy key: any SigningKey) async throws -> HostStatus {
        let data = try await send(request(method: "GET", path: "/status", key: key))
        return try JSONDecoder.fleet.decode(HostStatus.self, from: data)
    }

    func metrics(range: String, signedBy key: any SigningKey) async throws -> [MetricSample] {
        let data = try await send(request(method: "GET", path: "/metrics?range=\(range)", key: key))
        return try JSONDecoder.fleet.decode([MetricSample].self, from: data)
    }

    func logs(service: String, lines: Int, follow: Bool, signedBy key: any SigningKey) async throws -> some AsyncSequence<LogLine, any Error> {
        var components = URLComponents()
        components.path = "/logs"
        components.queryItems = [
            URLQueryItem(name: "service", value: service),
            URLQueryItem(name: "lines", value: String(lines)),
        ] + (follow ? [URLQueryItem(name: "follow", value: "true")] : [])

        // The idle timeout of a follow must outlast a quiet one, which the agent ends after 10 min.
        return try await stream(request(method: "GET", path: components.string ?? "/logs", key: key), idleTimeout: follow ? 660 : 15)
    }

    func clipboard(signedBy key: any SigningKey) async throws -> some AsyncSequence<Clipboard, any Error> {
        try await stream(request(method: "GET", path: "/clipboard", key: key), idleTimeout: 660)
    }

    func setClipboard(_ clipboard: Clipboard, signedBy key: any SigningKey) async throws {
        _ = try await send(request(method: "PUT", path: "/clipboard", body: JSONEncoder().encode(clipboard), key: key))
    }

    func restart(service: String, signedBy key: any SigningKey) async throws {
        let body = try JSONEncoder().encode(RestartRequest(service: service))
        _ = try await send(request(method: "POST", path: "/restart", body: body, key: key))
    }

    func reboot(signedBy key: any SigningKey) async throws {
        _ = try await send(request(method: "POST", path: "/reboot", key: key))
    }

    func approvals(signedBy key: any SigningKey) async throws -> Approvals {
        let data = try await send(request(method: "GET", path: "/approvals", key: key))
        return try JSONDecoder.fleet.decode(Approvals.self, from: data)
    }

    func answer(_ answer: ApprovalAnswer, signedBy key: any SigningKey) async throws {
        let body = try JSONEncoder().encode(answer)
        _ = try await send(request(method: "POST", path: "/approvals", body: body, key: key))
    }

    func setApprovals(_ settings: ApprovalSettings, signedBy key: any SigningKey) async throws {
        let body = try JSONEncoder().encode(settings)
        _ = try await send(request(method: "PUT", path: "/approvals", body: body, key: key))
    }

    func display(signedBy key: any SigningKey) async throws -> Display {
        let data = try await send(request(method: "GET", path: "/display", key: key))
        return try JSONDecoder.fleet.decode(Display.self, from: data)
    }

    func setDisplay(_ size: Display.Size, signedBy key: any SigningKey) async throws -> Display {
        let data = try await send(request(method: "PUT", path: "/display", body: JSONEncoder().encode(size), key: key))
        return try JSONDecoder.fleet.decode(Display.self, from: data)
    }

    func putKeySet(_ keySet: KeySet, signedBy key: any SigningKey) async throws {
        let body = try JSONEncoder().encode(keySet)
        _ = try await send(request(method: "PUT", path: "/keyset", body: body, key: key))
    }

    func enroll(token: String, keySet: KeySet) async throws -> Data {
        let body = try JSONEncoder().encode(EnrollRequest(token: token, keyset: keySet))
        return try await send(request(method: "POST", path: "/enroll", body: body, key: nil))
    }

    func enrollHost(token: String, keySet: KeySet) async throws -> String {
        try await JSONDecoder().decode(EnrollResponse.self, from: enroll(token: token, keySet: keySet)).name
    }

    func request(method: String, path: String, body: Data = Data(), key: (any SigningKey)?, now: Date = .now) throws -> URLRequest {
        guard let url = URL(string: "https://\(address)\(path)") else { throw URLError(.badURL) }

        var request = URLRequest(url: url)
        request.httpMethod = method
        if !body.isEmpty {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        if let key {
            for (name, value) in try RequestSigning.headers(method: method, path: path, body: body, target: spkiId, key: key, now: now) {
                request.setValue(value, forHTTPHeaderField: name)
            }
        }
        return request
    }

    func send(_ request: URLRequest) async throws -> Data {
        // The agent takes up to 30 s to answer a dialog or to change the display.
        let isSlow = ["POST /approvals", "PUT /display"].contains("\(request.httpMethod ?? "") \(request.url?.path ?? "")")
        // A sleeping Mac wakes up within 8 s of the first contact.
        let isCheck = request.url?.path == "/status" || request.url?.path == "/health"
        let session = makeSession(idleTimeout: isSlow ? 40 : isCheck ? 9 : 15)
        defer { session.finishTasksAndInvalidate() }

        let (bytes, response) = try await session.bytes(for: request, delegate: PinnedSessionDelegate(pin: spkiId))
        let data = try await Self.read(bytes)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            throw AgentError(status: status, message: String(decoding: data.prefix(500), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return data
    }

    private func stream<Line: Decodable & SendableMetatype>(_ request: URLRequest, idleTimeout: TimeInterval) async throws -> some AsyncSequence<Line, any Error> {
        let session = makeSession(idleTimeout: idleTimeout)
        let (bytes, response) = try await session.bytes(for: request, delegate: PinnedSessionDelegate(pin: spkiId))
        session.finishTasksAndInvalidate()

        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else { throw AgentError(status: status, message: "") }

        return bytes.lines.map { try JSONDecoder.fleet.decode(Line.self, from: Data($0.utf8)) }
    }

    // On the main actor this takes about 6 s per megabyte.
    @concurrent private nonisolated static func read(_ bytes: URLSession.AsyncBytes) async throws -> Data {
        var data = Data()
        for try await byte in bytes {
            guard data.count < 4_000_000 else { throw URLError(.dataLengthExceedsMaximum) }
            data.append(byte)
        }
        return data
    }

    // Each task gets the pin itself, because bytes(for:) ignores the delegate of its session.
    private func makeSession(idleTimeout: TimeInterval) -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = idleTimeout
        configuration.timeoutIntervalForResource = max(idleTimeout, 60)
        if DemoServer.serves(address) {
            configuration.protocolClasses = [DemoServer.self]
        }
        return URLSession(configuration: configuration)
    }
}

private struct RestartRequest: Encodable {
    let service: String
}

private struct EnrollRequest: Encodable {
    let token: String
    let keyset: KeySet
}

private struct EnrollResponse: Decodable {
    let name: String
}
