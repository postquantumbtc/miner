import Foundation

@main struct HistoryProbe {
    static func main() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let mainText = "qbc1zj8wr38865q28pdlkdmhytf9wjqndz4yp0365ml3z9x9nlgjpllxsf76jqg"
        let adenText = "aden1zj8wr38865q28pdlkdmhytf9wjqndz4yp0365ml3z9x9nlgjpllxs30r2r9"
        let main = try Payout(adenText, on: .main)
        let aden = try Payout(mainText.uppercased(), on: .aden)
        guard (try? Payout(mainText + "x", on: .aden)) == nil, (try? Payout("Q" + mainText.dropFirst(), on: .main)) == nil,
              main.address == mainText, aden.address == adenText, main.chain == .main, aden.chain == .aden,
              try Payout(mainText, on: .main).address == mainText, try Payout(adenText, on: .aden).address == adenText,
              main.script == aden.script else { throw MinerError("Network selection or address validation failed") }
        let found = Solution(hash: String(repeating: "1", count: 64), wire: Data([0x01]), attempts: 123,
                             seconds: 0.5, height: 42, reward: 5_000_000_001)
        let history = try History(directory: folder)
        let previous = MinerSettings(address: mainText, network: .aden, onlyOnAC: false)
        guard try history.restoreSettings(migrating: previous) == previous else { throw MinerError("Upgrade failed") }
        try history.saveNetwork(.main)
        try history.savePowerPreference(true)
        try history.saveAddress(adenText)
        try history.record(found, payout: main)
        try history.record(found, payout: main)
        try history.record(found, payout: aden)
        let restored = try History(directory: folder)
        guard try restored.restoreSettings(migrating: previous) == MinerSettings(address: adenText, network: .main, onlyOnAC: true)
        else { throw MinerError("Saved settings were lost on restart") }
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
