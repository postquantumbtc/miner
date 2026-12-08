import Foundation

enum BlockState: String, Codable { case unknown, active, orphaned, rejected }
struct BlockStatus: Decodable {
    let hash: String
    let state: BlockState
    let confirmations: Int
}

struct Service {
    var base = URL(string: "https://postquantumbtc.org/miner/v1")!

    private func request(_ chain: Chain, _ path: String) -> URLRequest {
        var request = URLRequest(url: base.appendingPathComponent(chain.rawValue).appendingPathComponent(path))
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 15
        return request
    }

    private func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, [200, 304].contains(http.statusCode) else {
            throw URLError(.badServerResponse)
        }
        return (data, http)
    }

    func work(_ chain: Chain, since: String? = nil) async throws -> (Data, String)? {
        var request = request(chain, "work")
        request.setValue(since, forHTTPHeaderField: "If-None-Match")
        let (data, response) = try await send(request)
        if response.statusCode == 304, since != nil { return nil }
        guard let etag = response.value(forHTTPHeaderField: "ETag"), !data.isEmpty else {
            throw URLError(.cannotParseResponse)
        }
        return (data, etag)
    }

    func status(_ chain: Chain, hash: String, submit wire: Data? = nil) async throws -> BlockStatus {
        var request = request(chain, wire == nil ? "blocks/" + hash : "blocks")
        if let wire {
            request.httpMethod = "POST"
            request.httpBody = wire
            request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        }
        let (data, _) = try await send(request)
        let result = try JSONDecoder().decode(BlockStatus.self, from: data)
        guard result.hash == hash, (result.state == .active) == (result.confirmations > 0) else {
            throw URLError(.cannotParseResponse)
        }
        return result
    }
}
