import Foundation

/// Runs the production worker and gateway client against two disposable Core peers.
@main struct WorkerProbe {
    static func main() async throws {
        let args = CommandLine.arguments
        let engine = try await NeuralWork.load(from: URL(fileURLWithPath: args[1]))
        for (seed, expected) in [
            (Data(0..<32), "4697f3605b1e409f902a23ed4bdb9d7658886a6c61230436ede572f2cdb1c34c"),
            (Data(repeating: 0, count: 32), "183637523575a0aec5be9bc41babcca5d18f12f1100a27b4a39763cfb9669c40")
        ] {
            let actual = try engine.commitment(seed: seed).hex
            guard actual == expected else { throw MinerError("Core reference vector mismatch: \(actual)") }
        }
        if args.count == 2 { print("Core reference vectors passed on Neural Engine."); return }
        let search = Search(engine: engine, utility: URL(fileURLWithPath: args[2]))
        let payout = try Payout(args[4], on: .regtest)
        let service = Service(base: URL(string: args[3])!)
        for height in 1...2 {
            guard let (template, _) = try await service.work(.regtest) else { throw MinerError("Missing work") }
            try await search.prepare(template, payout: payout)
            while true {
                let slice = try await search.advance()
                if let found = slice.solution {
                    let status = try await service.status(.regtest, hash: found.hash, submit: found.wire)
                    guard found.height == height, status.state == .active else { throw MinerError("Not on active chain") }
                    print("\(found.height) \(found.hash) \(found.attempts) \(found.seconds) \(found.reward)")
                    break
                }
            }
        }
    }
}
