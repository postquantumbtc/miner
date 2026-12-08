import Foundation

@main struct HistoryProbe {
    static func main() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let main = try Payout("qbc1zj8wr38865q28pdlkdmhytf9wjqndz4yp0365ml3z9x9nlgjpllxsf76jqg")
        let aden = try Payout("aden1zj8wr38865q28pdlkdmhytf9wjqndz4yp0365ml3z9x9nlgjpllxs30r2r9")
        guard (try? Payout(main.address + "x")) == nil, (try? Payout("Q" + main.address.dropFirst())) == nil,
              main.script == aden.script, main.chain != aden.chain else { throw MinerError("Address validation failed") }
        let found = Solution(hash: String(repeating: "1", count: 64), wire: Data([0x01]), attempts: 123,
                             seconds: 0.5, height: 42, reward: 5_000_000_001)
        let history = try History(directory: folder)
        try history.record(found, payout: main)
        try history.record(found, payout: main)
        try history.record(found, payout: aden)
        let restored = try History(directory: folder)
        guard try restored.records().count == 2, try restored.totals(.main).earned == 0,
              try restored.records().allSatisfy({ $0.pendingWire == found.wire }) else { throw MinerError("Pending recovery failed") }
        for (state, depth, expected) in [(BlockState.active, 1, found.reward), (.active, 101, found.reward),
                                          (.orphaned, -1, 0), (.active, 1, found.reward)] {
            try restored.update(BlockStatus(hash: found.hash, state: state, confirmations: depth), chain: .main)
            let total = try restored.totals(.main)
            guard total.earned == expected, total.maturing == (depth == 1 ? expected : 0),
                  try restored.totals(.aden).earned == 0 else { throw MinerError("Reward reconciliation failed") }
        }
        print("Address validation, pending recovery, duplicate, maturity, reorganization and network totals passed.")
    }
}
