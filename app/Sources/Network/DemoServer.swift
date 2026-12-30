import Foundation

nonisolated final class DemoServer: URLProtocol, @unchecked Sendable {
    private var answer: Task<Void, Never>?

    // .example is reserved, so a real host can never have such an address.
    static func serves(_ address: String) -> Bool {
        address.contains(".example:")
    }

    override class func canInit(with request: URLRequest) -> Bool { true }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        answer = Task {
            do {
                try await respond()
            } catch {
                guard !Task.isCancelled else { return }
                client?.urlProtocol(self, didFailWithError: error)
            }
        }
    }

    override func stopLoading() {
        answer?.cancel()
    }

    private func respond() async throws {
        guard let url = request.url, let host = url.host()?.split(separator: ".").first else { throw URLError(.badURL) }

        try await Task.sleep(for: .milliseconds(300))
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let service = query.first { $0.name == "service" }?.value
        let range = query.first { $0.name == "range" }?.value
        let (status, data): (Int, Data)
        do {
            data = try await DemoFleet.shared.answer(method: request.httpMethod ?? "GET", path: url.path(), host: String(host), service: service, range: range, headers: request.allHTTPHeaderFields ?? [:], body: body())
            status = 200
        } catch let error as AgentError {
            data = Data(error.message.utf8)
            status = error.status
        }
        guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil) else { throw URLError(.badURL) }

        try Task.checkCancellation()
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)

        while let service, query.contains(where: { $0.name == "follow" }) {
            try await Task.sleep(for: .seconds(1.5))
            let line = try await DemoFleet.shared.nextLogLine(of: service, on: String(host))
            client?.urlProtocol(self, didLoad: line)
        }
        client?.urlProtocolDidFinishLoading(self)
    }

    private func body() -> Data {
        guard let stream = request.httpBodyStream else { return request.httpBody ?? Data() }

        stream.open()
        defer { stream.close() }

        var body = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 {
            body.append(contentsOf: buffer[..<count])
        }
        return body
    }
}
